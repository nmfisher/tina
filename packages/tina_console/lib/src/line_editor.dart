import 'dart:async';
import 'dart:collection';
import 'package:logging/logging.dart';

import 'backend/ansi_input_backend.dart';
import 'backend/input_backend.dart';
import 'package:fuzzy_ranker/fuzzy_ranker.dart';
import 'completion_picker.dart';
import 'bang_words.dart';
import 'dialog_layout.dart';
import 'focus_manager.dart';
import 'input_event.dart';
import 'input_session.dart';
import 'input_latency.dart';
import 'platform_env.dart';
import 'input_log.dart';
import 'paste_audit.dart';
import 'text_line_input.dart';
import 'menu_bar.dart';
import 'modal_surface.dart';
import 'panel_input.dart';
import 'rect.dart';
import 'screen.dart';

/// Async raw-mode line editor. Renders into [Screen.input] (an
/// [InputRegion]); overlays for the picker and Ctrl-C dialog are owned by
/// helper objects, each backed by its own [OverlayRegion]. The editor
/// itself never emits ANSI directly — every change goes through the
/// screen's clipping primitives.
class LineEditor {
  static final _log = Logger('tina_console.editor');
  final Screen screen;

  /// When true, emit parsed events at FINE through package:logging for input
  /// issues (e.g. Alt/Option key handling), keeping stderr free for the UI.
  final bool debugKeys;

  final InputBackend _input;

  /// True when the input backend was constructed by this editor and must be
  /// disposed by [close]. An externally-provided backend (e.g. the notcurses
  /// backend supplied by the coordinator) is owned by its creator, which
  /// disposes it explicitly via [disposeInput] during teardown.
  final bool _ownsInput;

  // Mutable slot holding the current immutable [TextLineInput] value; each
  // edit reassigns it (the model itself is never mutated in place).
  TextLineInput _edit = TextLineInput();
  late final CompletionPicker _picker;

  // Reverse-incremental-search state (readline Ctrl-R style). When
  // [_searchActive] is true every key is routed to [_handleSearchEvent] while
  // the user types a query; the current match is shown in place of the draft
  // and accepting it replaces the buffer without submitting.
  bool _searchActive = false;
  String _searchQuery = '';
  int _searchIndex = -1; // index into _edit.history of the current match
  String? _searchMatch; // matched line text, or null when none/failed
  bool _searchFailed = false; // last lookup found no match
  // A second picker for `/`-command completion (opens only at the start of an
  // empty line; accepts the command plus a trailing space). At most one of
  // [_picker], [_commandPicker] and [_bangPicker] is active at a time.
  late final CompletionPicker _commandPicker;

  // The `!`-mode picker: opened by Tab on a shell passthrough line, not by a
  // trigger character (popping the full PATH listing on every bang line
  // would be noise). Its provider flips between the command-word source and
  // the path-word source each time it opens.
  late final CompletionPicker _bangPicker;

  StreamSubscription<InputEvent>? _sub;
  String _prompt = '';

  /// Optional live prompt for conversation input, evaluated on each repaint.
  /// Does not change input text or key-only approval/question reads.
  String Function()? promptBuilder;
  String get _currentPrompt => promptBuilder?.call() ?? _prompt;

  /// Leading draft characters represented by the prompt instead of the
  /// editable display. The underlying input and history remain unchanged.
  int Function(String draft)? hiddenInputPrefixLength;

  /// How many key events have reached the editor. A rising count with no new
  /// presentation is what the stuck check looks for.
  int _keyCount = 0;

  /// Extra state the app wants recorded beside the editor's own — session id,
  /// whether the agent is busy, queued messages, whether a permission question
  /// is waiting. Set once by whoever wires the editor; null in tests and
  /// headless runs, where the editor-only fields still get logged.
  Map<String, Object?> Function()? describeState;

  /// Key events seen so far. Read by the stuck check.
  int get keyCount => _keyCount;

  Completer<String?>? _completer;
  final _quit = Completer<void>();

  /// Exit requested by Ctrl+C with an empty conversation input.
  bool get quitRequested => _quit.isCompleted;
  Future<void> get whenQuit => _quit.future;
  void Function(String)? _lineSink;
  Completer<InputEvent>? _keyCompleter;
  _EditorInputSession? _inputSession;
  // Whether the armed [_keyCompleter] yields to the focus ring's global keys
  // (see [readKey]). Cleared with the completer it belongs to.
  bool _keyCompleterGlobal = false;
  bool _keyAcceptsPaste = false;
  bool _keyPanelNavigation = true;
  void Function()? _restoreKeyMonitor;
  // Turn token serializing concurrent [readKey] callers. readKey overwrites
  // [_keyCompleter] with no save/restore, so without serialization a second
  // caller would orphan the first (it would never complete). Non-null while a
  // readKey call owns the input; later callers await it.
  Completer<void>? _readKeyTurn;
  void Function()? _cancelHandler;

  // Queue-mode state (active during cancel monitoring when queue params set).
  // An immutable TextLineInput value, not bare fields, so the same cursor
  // motion (word jumps, home/end, kills) works while typing mid-turn as in a
  // live readLine — pre-tin-m8r3 every arrow was dropped in this mode.
  TextLineInput _qEdit = const TextLineInput();
  ({String buffer, int cursor})? _capturedDraft;
  void Function(String)? _onQueueSubmit;
  int _qCount = 0;
  int Function()? _queueCountProvider;
  bool _queueModeActive = false;

  /// Optional menu bar that intercepts Alt+letter and F10 keys.
  MenuBar? _menuBar;
  set menuBar(MenuBar? bar) {
    _menuBar = bar;
    // Activating the menu via F10/Alt also makes it the focused panel.
    if (bar != null) {
      bar.onRequestFocus = () {
        final fm = _focusManager;
        if (fm != null) fm.focusPanel(bar);
      };
    }
  }

  /// Optional focus manager. Ctrl+G enters panel cycling; prompts and modal
  /// overlays take priority over panel input. An exclusive [PanelInputTarget]
  /// receives other keys before app shortcuts or shared editing.
  FocusManager? _focusManager;
  set focusManager(FocusManager? fm) => _focusManager = fm;
  FocusManager? get focusManager => _focusManager;

  /// Modal overlays registered for first-claim input dispatch. While a
  /// surface's [ModalSurface.isActive] is `true`, it sees every event before
  /// the focus ring, menu bar, focused panel, or the editor — letting an open
  /// overlay capture keys (arrows, Esc) those layers would otherwise consume.
  /// First active surface to return `true` wins; later surfaces are skipped.
  /// See [registerModal].
  final List<ModalSurface> _modals = [];

  /// Register [surface] to receive first-claim input dispatch while it is
  /// active. Order matters: surfaces are offered events in registration order.
  void registerModal(ModalSurface surface) => _modals.add(surface);

  final _shortcuts = <bool Function(InputEvent)>[];

  /// Frontend bindings run below modal/key readers and above ordinary editing.
  /// The disposer removes only this registration.
  void Function() registerShortcut(bool Function(InputEvent) handler) {
    _shortcuts.add(handler);
    return () => _shortcuts.remove(handler);
  }

  /// Remove [surface] from first-claim dispatch. No-op if not registered.
  void unregisterModal(ModalSurface surface) => _modals.remove(surface);

  /// Handle a single Esc that reaches the chat input.
  bool Function()? onEscape;

  /// Cancel active session work before a draft, picker or dialog consumes Esc.
  /// Return true only when there is work to cancel. The editor then releases
  /// input captures and dismisses overlays while preserving the unsent draft.
  bool Function()? onCancelRequest;

  /// Cancel pending work on rapid Esc-Esc, before any panel or prompt can
  /// consume it. The editor also releases pending key reads, dismisses input
  /// overlays, returns focus home, and clears the draft.
  bool Function()? onDoubleEscape;

  /// Legacy interrupt hook. Ctrl+C clears the draft or requests exit directly.
  @Deprecated('Ctrl+C clears input or quits; this hook is never called')
  bool Function()? onInterrupt;

  /// Called for Ctrl+O — the panel-maximize toggle. Offered after the
  /// modal layer but before the focus ring (so it works both while cycling —
  /// for the *highlighted* panel — and on the focused panel). Return `true`
  /// to consume the event (a panel was maximized), `false` to let it fall
  /// through. Lets the app layer render the highlighted panel as a popup
  /// without adding app-specific keys to the editor's core dispatch.
  bool Function()? onMaximizeToggle;

  /// Called for Ctrl+R — offered at the same dispatch rank as
  /// [onMaximizeToggle] (after the modal layer, before the focus ring), so
  /// the app-level viewer it opens works from any focus. Return `true` to
  /// consume the event (the viewer opened), `false` to let it fall through.
  bool Function()? onRawView;

  /// Called for Ctrl+P — the plan overlay toggle. Same dispatch rank as
  /// [onMaximizeToggle] / [onRawView] (after the modal layer, before the
  /// focus ring), so the overlay can be toggled from any focus. Return
  /// `true` to consume the event, `false` to let it fall through.
  bool Function()? onPlanToggle;

  /// The Ctrl+B app hook (tina: the transcript block cursor). Same dispatch
  /// rank as the raw-view hook: it must work from any focus, including while an
  /// approval prompt has an armed readKey, so the cursor cannot be swallowed by
  /// whatever happens to own the keyboard. True when the hook consumed the key.
  bool Function()? onBlockCursor;

  /// The Ctrl+X app hook (tina: close the focused panel). Same dispatch rank
  /// as the block-cursor hook — from any focus, and offered while a prompt or
  /// approval owns the keyboard, because closing a panel is window management,
  /// not text. The hook declines (false) when nothing qualifies — the focused
  /// panel is not closable — and the key is then dropped, never typed.
  bool Function()? onClosePanel;

  /// Called for an Alt+key event the editor doesn't bind internally (anything
  /// other than Alt+b/d/f word editing). Return `true` to consume the event,
  /// `false` to let it fall through and be ignored. Lets the app layer bind
  /// Alt+number / Alt+letter shortcuts (e.g. session switching) without adding
  /// app-specific keys to the editor's core dispatch.
  bool Function(AltKey key)? onAltKey;

  /// Called for Shift+Tab (backtab). Offered at the same dispatch rank as
  /// [onMaximizeToggle] — after the modal layer, before the focus ring — and
  /// in queue mode alongside it, so the app-level binding works from any
  /// focus and while a turn is running. Return `true` to consume the event,
  /// `false` to let it fall through (the editor binds nothing for backtab, so
  /// a declining hook means the key is dropped, never typed).
  bool Function()? onBackTab;

  /// Timestamp of the last standalone ESC at the prompt, for double-Esc
  /// detection. Null after a double completes or the window elapses.
  DateTime? _lastEsc;
  DateTime? _lastGlobalEsc;
  Completer<void> _cancelKeyReads = Completer<void>();

  /// [debugDoubleEscWindow] overrides it in tests: a fresh kernel compile
  /// reshuffles async timing enough to overflow a fixed window
  /// nondeterministically (the coordinator's double-Esc test flips per
  /// compile without this seam).
  static const Duration _doubleEscWindow = Duration(milliseconds: 450);
  static Duration? debugDoubleEscWindow;
  static Duration get _activeDoubleEscWindow =>
      debugDoubleEscWindow ?? _doubleEscWindow;

  /// Called when a non-fatal error is caught (e.g. a [CompletionProvider]
  /// that throws).
  final void Function(Object error, StackTrace stack)? onError;

  /// Source of `@` completion suggestions. Delegates to the [CompletionPicker].
  CompletionProvider? get completionProvider => _picker.provider;
  set completionProvider(CompletionProvider? p) => _picker.provider = p;

  /// Source of `/` command suggestions for the command palette. Null (the
  /// default) leaves the `/` picker inert — set by the host (e.g. the TUI
  /// coordinator) to enable slash autocompletion.
  CompletionProvider? get commandProvider => _commandPicker.provider;
  set commandProvider(CompletionProvider? p) => _commandPicker.provider = p;

  /// Sources for Tab completion on `!`-mode (shell passthrough) lines:
  /// command names for the first word after the `!`, file paths for later
  /// words. Null (the default, and always under the wasm compilation, where
  /// spawning and the filesystem are host-owned) leaves Tab inert there.
  BangCompletion? bangCompletion;

  /// When true, macOS Option+letter characters are mapped to [AltKey] events
  /// so menus work without "Use Option as Meta" enabled in the terminal.
  final bool macosOptionAsMeta;

  LineEditor({
    required this.screen,
    InputBackend? input,
    this.onError,
    this.macosOptionAsMeta = false,
    this.debugKeys = false,
    Duration escapeTimeout = const Duration(milliseconds: 150),
  })  : _input = input ??
            AnsiInputBackend(
              io: screen.io,
              macosOptionAsMeta: macosOptionAsMeta,
              escapeTimeout: escapeTimeout,
            ),
        _ownsInput = input == null {
    _picker = CompletionPicker(screen, onError: onError);
    _commandPicker = CompletionPicker.commandPicker(screen, onError: onError);
    _bangPicker = CompletionPicker(
      screen,
      onError: onError,
      // Results carry their own sigil: '!cmd' for the command word, a
      // (re-quoted) path for argument words. Accepted text gains a trailing
      // space so the next word is ready to type.
      trigger: 0x21,
      prependTriggerOnAccept: false,
      acceptSuffix: ' ',
      // Never auto-open on a typed character; Tab opens this picker.
      shouldOpen: (buffer, cursor) => false,
    );
  }

  /// The input backend this editor reads from. Exposed so the host (e.g.
  /// `bin/tina.dart`) can pass it to other components that synthesize key
  /// events.
  InputBackend get input => _input;

  // -- Public API ---------------------------------------------------------

  /// Keep one editor armed across submissions. The callback runs at the input
  /// event boundary, so queued lines and focus changes in the same byte burst
  /// cannot lose text or assign it to a different view.
  Future<void> readLines(String prompt,
      {required void Function(String) onLine}) async {
    if (_lineSink != null || _completer != null)
      throw StateError('input already owned');
    _lineSink = onLine;
    try {
      await readLine(prompt);
    } finally {
      _lineSink = null;
    }
  }

  Future<String?> readLine(String prompt) async {
    await _input.ready;
    if (quitRequested) return null;
    _prompt = prompt;
    _edit = _edit.clear().resetNavigation();
    final draft = _capturedDraft;
    _capturedDraft = null;
    if (draft != null) _edit = _edit.loadState(draft.buffer, draft.cursor);
    _picker.reset();
    _commandPicker.reset();
    _bangPicker.reset();
    _completer = Completer<String?>();
    _redraw();
    _ensureListening();
    return _completer!.future;
  }

  /// Snapshot of the next emergency cancellation. Capture once for an entire
  /// interaction, so nested dialogs cannot reopen after double-Esc.
  Future<void> get inputCancelled => _cancelKeyReads.future;

  /// Acquire the keyboard before painting a dialog, then dispose after its
  /// final decision. Reads never release ownership and do not use a timer.
  InputSession openInputSession({
    bool globalKeys = false,
    bool panelNavigation = true,
    bool mouse = false,
    bool acceptPaste = true,
    bool releaseOnEscape = false,
    Future<void>? cancelSignal,
  }) {
    if (_inputSession != null || _readKeyTurn != null) {
      throw StateError('another dialog owns the keyboard');
    }
    final resumeMouse = mouse ? screen.bindMouseSelection() : screen.pauseMouseSelection();
    _burstTimer?.cancel();
    _burstTimer = null;
    _pending.clear();
    final generation = _monitorGeneration;
    final savedCancel = _cancelHandler;
    final savedSubmit = _onQueueSubmit;
    _cancelHandler = null;
    _onQueueSubmit = null;
    late final _EditorInputSession session;
    var released = false;
    void release() {
      if (released) return;
      released = true;
      resumeMouse();
      if (identical(_inputSession, session)) {
        if (_input case SynchronousInputBackend backend) {
          backend.synchronousDispatch = false;
        }
        _inputSession = null;
      }
      if (_monitorGeneration == generation) {
        _cancelHandler = savedCancel;
        _onQueueSubmit = savedSubmit;
      }
    }

    session = _EditorInputSession(
      globalKeys: globalKeys,
      panelNavigation: panelNavigation,
      acceptPaste: acceptPaste,
      releaseOnEscape: releaseOnEscape,
      release: release,
      onDispose: () {
        release();
        _heldPastes.addAll(session.heldPastes);
        session.heldPastes.clear();
        _scheduleHeldPasteDelivery();
      },
    );
    _inputSession = session;
    if (_input case SynchronousInputBackend backend) {
      backend.synchronousDispatch = true;
    }
    if (cancelSignal != null) {
      unawaited(Future.any([cancelSignal, session.closed]).then((_) {
        session.cancel();
      }));
    }
    _ensureListening();
    return session;
  }

  Future<InputEvent> Function() captureKeyReader(
      {bool globalKeys = false,
      bool acceptPaste = false,
      Future<void>? cancelSignal}) {
    final cancel = Future.any([
      inputCancelled,
      if (cancelSignal != null) cancelSignal,
    ]);
    return () => readKey(
        globalKeys: globalKeys, acceptPaste: acceptPaste, cancelSignal: cancel);
  }

  /// A screen-owning form has closed. Stop treating the next conversation
  /// keystrokes as overflow for another field in that form.
  /// Call after its last key read has settled, before returning to the draft.
  void endKeyCaptureWindow() {
    if (_readKeyTurn != null) return;
    _burstTimer?.cancel();
    _burstTimer = null;
    _burstForm = false;
    final pending = List<InputEvent>.of(_pending);
    _pending.clear();
    for (final event in pending) {
      _onEventInner(event);
    }
  }

  /// Wait for the next input event. Suspends any active cancel-monitor for
  /// the duration so a Y/N prompt can read its keystroke without ESC
  /// triggering a cancellation in the parent agent loop.
  ///
  /// Serialized: if another [readKey] is already in flight, this call waits
  /// for it to finish before claiming the key stream. Without serialization a
  /// second caller would overwrite [_keyCompleter] and orphan the first (it
  /// would never complete) — which matters because a background sub-agent
  /// spend-trip can fire the pause dialog's readKey while askPermission or
  /// /settings already holds one.
  ///
  /// With [globalKeys], the focus ring's navigation keys (Ctrl+G/Ctrl+W panel
  /// cycling, Esc return-home, and every key while cycling is engaged) are
  /// handled by the editor instead of being delivered here — a global
  /// shortcut must never become prompt input (tin-c5nw: Ctrl+G at an open
  /// approval used to answer it as a deny). Approval and gate prompts pass
  /// `true`; overlays that own the whole screen keep the default.
  /// Set [panelNavigation] to false when arrows select an answer even while
  /// another panel is focused.
  /// [cancelSignal] releases this read as Ctrl+C, including while queued behind
  /// another reader. A late signal never cancels a subsequent reader.
  /// [acceptPaste] lets a prompt's text field receive bracketed paste. Keep it
  /// false for approval choices so pasted text cannot select an answer.
  Future<InputEvent> readKey(
      {bool globalKeys = false,
      bool panelNavigation = true,
      bool acceptPaste = false,
      Future<void>? cancelSignal}) async {
    if (quitRequested) return ControlKey(ControlCode.ctrlC);
    var cancelled = false;
    final cancellation = _cancelKeyReads;
    final stop = Future.any([
      cancellation.future,
      if (cancelSignal != null) cancelSignal,
    ]).then((_) {
      cancelled = true;
    });
    // Compatibility reads wait for the whole owned dialog, never consume its
    // queue or replace its reader between paints.
    while (_inputSession != null) {
      final session = _inputSession!;
      await Future.any([session.closed, stop]);
      if (cancelled) return ControlKey(ControlCode.ctrlC);
    }
    // Overflow chars from a paste are drained to the next readKey ONLY while
    // the burst window is still open (the paste is still arriving). Once the
    // window has expired the queued chars are stale — they must never answer
    // a later readKey such as an approval prompt, or the approval consumes a
    // leftover paste char (not y/a/d) as a deny. Drop them instead.
    final burstOpen = _burstTimer != null;
    if (burstOpen && _pending.isNotEmpty) {
      if (PasteAudit.enabled) {
        PasteAudit.log(
          'readKey: burst window open, handing off first of '
          '${_pending.length} pending overflow events',
        );
      }
      // Keep the remaining burst alive while a chained form consumes it.
      // Cancelling the timer before returning the first overflow character
      // made the next read drop every remaining character.
      final event = _pending.removeAt(0);
      _burstTimer?.cancel();
      _burstTimer = Timer(
          Duration(milliseconds: _burstWindowMs), () => _burstTimer = null);
      return event;
    }
    _burstTimer?.cancel();
    _burstTimer = null;
    if (PasteAudit.enabled && _pending.isNotEmpty) {
      PasteAudit.log(
        'readKey: burst window EXPIRED, DROPPING ${_pending.length} '
        'pending overflow events '
        '(${_pendingChars()} chars)',
      );
    }
    _pending.clear();

    while (_readKeyTurn != null) {
      await Future.any([_readKeyTurn!.future, stop]);
      if (cancelled) return ControlKey(ControlCode.ctrlC);
    }
    if (cancelled || !identical(cancellation, _cancelKeyReads)) {
      return ControlKey(ControlCode.ctrlC);
    }
    final turn = Completer<void>();
    _readKeyTurn = turn;
    try {
      return await _readKeyOnce(globalKeys, panelNavigation, acceptPaste, stop);
    } finally {
      _readKeyTurn = null;
      turn.complete();
    }
  }

  /// True while a dialog session owns input or a legacy [readKey] is waiting.
  bool get isReadingKey => _inputSession != null || _keyCompleter != null;

  /// Completion owns its page keys while a picker is visible.
  bool get isCompleting => _activePicker != null;

  int _monitorGeneration = 0;

  Future<InputEvent> _readKeyOnce(bool globalKeys, bool panelNavigation,
      bool acceptPaste, Future<void>? stop) {
    final resumeMouse = screen.pauseMouseSelection();
    final c = Completer<InputEvent>();
    final savedGeneration = _monitorGeneration;
    final savedCancel = _cancelHandler;
    final savedQueueSubmit = _onQueueSubmit;
    _cancelHandler = null;
    _onQueueSubmit = null;
    _keyCompleter = c;
    _keyCompleterGlobal = globalKeys;
    _keyPanelNavigation = panelNavigation;
    _keyAcceptsPaste = acceptPaste;
    var restored = false;
    void restoreMonitor() {
      if (restored) return;
      restored = true;
      // The turn can finish (or another input owner can begin) while the
      // approval read unwinds. Never resurrect that expired busy monitor.
      if (_monitorGeneration == savedGeneration) {
        _cancelHandler = savedCancel;
        _onQueueSubmit = savedQueueSubmit;
      }
      _restoreKeyMonitor = null;
    }

    _restoreKeyMonitor = restoreMonitor;
    stop?.then((_) {
      // A late cancellation must not settle a newer modal's read.
      if (identical(_keyCompleter, c)) {
        _keyCompleter = null;
        c.complete(ControlKey(ControlCode.ctrlC));
        // Cancelling just the dialog preserves the conversation draft.
        // Emergency cancellation and quit clear held pastes themselves.
        _scheduleHeldPasteDelivery();
      }
    });
    _ensureListening();
    if (debugKeys) {
      _log.fine('[readkey] armed');
    }
    return c.future.whenComplete(() {
      resumeMouse();
      restoreMonitor();
      _keyCompleterGlobal = false;
      _keyAcceptsPaste = false;
      if (debugKeys) {
        _log.fine('[readkey] completed');
      }
    });
  }

  /// Keep the stdin subscription active while the agent is running so that a
  /// single-byte ESC press (not the prefix of an escape sequence) fires
  /// [onCancel]. When [onQueueSubmit] is provided, keystrokes during agent
  /// processing are echoed in the input region and submitted on Enter.
  /// [queueCountProvider] reports the actual queue size when submissions can
  /// also execute immediately instead of entering the queue.
  void beginCancelMonitor(
    void Function() onCancel, {
    void Function(String)? onQueueSubmit,
    int queueCount = 0,
    int Function()? queueCountProvider,
  }) {
    _monitorGeneration++;
    _cancelHandler = onCancel;
    _onQueueSubmit = onQueueSubmit;
    final draft = _capturedDraft;
    if (onQueueSubmit != null && draft != null) {
      _qEdit = TextLineInput(buffer: draft.buffer, cursor: draft.cursor);
      _capturedDraft = null;
    } else {
      _qEdit = const TextLineInput();
    }
    _qCount = queueCount;
    _queueCountProvider = queueCountProvider;
    _queueModeActive = onQueueSubmit != null;
    if (_queueModeActive) _renderQueueDisplay();
    _ensureListening();
  }

  void endCancelMonitor() {
    _monitorGeneration++;
    _cancelHandler = null;
    if (_queueModeActive) _renderQueueDisplay();
    _queueModeActive = false;
    _onQueueSubmit = null;
    _qEdit = const TextLineInput();
    _qCount = 0;
    _queueCountProvider = null;
  }

  /// While a slow command dispatch runs (e.g. `/compact` summarizing through
  /// an LLM call), no [readLine] is armed — pre-tin-y8kh, keystrokes in that
  /// window were dropped on the floor and the user had to retype. This arms
  /// the same queue-mode capture used mid-turn: keystrokes are echoed in the
  /// input region and handed to [onSubmit] on Enter (multi-entry works —
  /// Enter does not end the capture). Cancel stays inert; Ctrl+C clears the
  /// draft or quits, as in queue mode. Pairs with
  /// [endInputCaptureWindow]; [readKey] save/restores the monitor around an
  /// approval prompt, so a nested prompt during the window is safe. No-op to
  /// end when nothing is armed (the window never spans a [readLine], so the
  /// monitor cannot be someone else's).
  void beginInputCaptureWindow(void Function(String) onSubmit,
      {int queueCount = 0}) {
    beginCancelMonitor(() {}, onQueueSubmit: onSubmit, queueCount: queueCount);
  }

  void endInputCaptureWindow() {
    if (!_queueModeActive) return;
    // A replacement instruction may already be partly typed while a cancelled
    // command unwinds. Hand that draft to readLine instead of erasing it.
    if (_qEdit.buffer.isNotEmpty) {
      _capturedDraft = (buffer: _qEdit.buffer, cursor: _qEdit.cursor);
    }
    endCancelMonitor();
  }

  void pause() => _sub?.pause();
  void resume() => _sub?.resume();

  /// Re-render the current input line. Use after the screen was repainted
  /// underneath an active [readLine] (e.g. a session switch erased and
  /// redrew the chat area).
  void refresh() {
    if (_readKeyTurn != null || _modals.any((m) => m.isActive)) return;
    if (_completer == null && !_queueModeActive) return;
    if (_queueModeActive) {
      _renderQueueDisplay();
    } else {
      _redraw();
    }
  }

  /// Snapshot the current edit state so the coordinator can save/restore
  /// per-panel input buffers.
  ({String buffer, int cursor}) get editState =>
      (buffer: _edit.buffer, cursor: _edit.cursor);

  /// The visible conversation draft, including input typed during a turn.
  String get draftText => _queueModeActive ? _qEdit.buffer : _edit.buffer;

  /// Stop the input backend's event source (polling timer, stdin listener)
  /// without tearing down the rest of the editor. Used during teardown so the
  /// backend doesn't outlive the screen / notcurses context.
  void disposeInput() => _input.dispose();

  /// Whether the editor is actively accepting input (a [readLine] is in
  /// flight or queue mode is on). When false, [_edit] is either empty or
  /// stale, and the per-panel saved state is authoritative.
  bool get isEditing => _completer != null || _queueModeActive;

  /// The pending conversation input. Modal key reads preserve its draft.
  Future<String?>? get pendingLine => _completer?.future;

  /// Load edit state from a panel and render the input line, even when no
  /// [readLine] is active — unlike [refresh], this always paints.
  void loadEditState(String buffer, int cursor) {
    // Saved state carries only real text; any prior placeholder spans no
    // longer apply.
    _edit = _edit.loadState(buffer, cursor);
    if (_readKeyTurn != null || _modals.any((m) => m.isActive)) return;
    _redraw();
  }

  /// Seed Up/Down recall from a restored conversation's user messages.
  /// Transcript rendering is separate from the editor's command history.
  void restoreHistory(Iterable<String> lines) {
    var restored = _edit.copyWith(history: const []).resetNavigation();
    for (final line in lines) {
      restored = restored.addHistory(line);
    }
    _edit = restored;
  }

  /// Overflow CharInput events from a paste burst, queued between readKey
  /// calls so they reach the overlay instead of _dispatchEvent.
  final List<InputEvent> _pending = [];
  Timer? _burstTimer;

  /// PasteInputs held while a global readKey (approval / gate prompt) is
  /// armed — tin-w8dl. Delivered through [_onEventInner] once the prompt's
  /// readKey completes; a chained prompt re-arms first and re-holds them.
  /// Emergency cancellation and quit discard these with the pending draft.
  final List<PasteInput> _heldPastes = [];

  /// Deliver held pastes one microtask after a readKey completes — after the
  /// completer's awaiter runs, so a prompt that chains into the next readKey
  /// re-holds rather than races. Re-entry safe: empty list is a no-op.
  void _scheduleHeldPasteDelivery() {
    if (_heldPastes.isEmpty) return;
    if (PasteAudit.enabled) {
      PasteAudit.log('delivering ${_heldPastes.length} held paste(s)');
    }
    scheduleMicrotask(() {
      if (_heldPastes.isEmpty) return;
      // A scheduled delivery must not resurrect a draft after quit.
      if (quitRequested) {
        _heldPastes.clear();
        return;
      }
      // Text pasted before entering a prompt's editor belongs to the draft,
      // not to that newly opened field. Only fresh pastes enter the field.
      if (_inputSession?.acceptPaste == true ||
          _keyCompleterGlobal && _keyAcceptsPaste) return;
      final deliver = List<PasteInput>.of(_heldPastes);
      _heldPastes.clear();
      for (final paste in deliver) {
        _onEventInner(paste);
      }
    });
  }

  /// How long (in ms) after completing a readKey we continue to intercept
  /// CharInput events. Paste bytes arrive within microseconds; normal typing
  /// has 30+ ms between key events.
  static const _burstWindowMs = 10;
  bool _burstForm = false;

  /// Release input and UI resources while the screen is still alive. Hosts
  /// leaving an alternate screen can defer diagnostics until normal stdout
  /// is restored by passing false and then calling [reportInputLatency].
  void close({bool reportLatency = true}) {
    _inputSession?.dispose();
    // tin-w8dl: pastes still held behind an open readKey must reach the
    // buffer before the input stream dies, or a shutdown mid-prompt drops
    // them. Direct dispatch — no readKey can usefully complete at close.
    if (_heldPastes.isNotEmpty) {
      final deliver = List<PasteInput>.of(_heldPastes);
      _heldPastes.clear();
      for (final paste in deliver) {
        _dispatchEvent(paste);
      }
    }
    _sub?.cancel();
    _sub = null;
    _burstTimer?.cancel();
    _burstTimer = null;
    if (_ownsInput) _input.dispose();
    _picker.dispose();
    _commandPicker.dispose();
    _bangPicker.dispose();
    if (reportLatency) reportInputLatency();
  }

  /// Print optional latency diagnostics after the terminal has been restored.
  void reportInputLatency() {
    if (InputLatency.enabled) {
      final s = InputLatency.snapshot();
      platformWriteStderr('[input-latency] count=${s.count} '
          'p50=${s.p50Millis.toStringAsFixed(3)}ms '
          'p95=${s.p95Millis.toStringAsFixed(3)}ms '
          'p99=${s.p99Millis.toStringAsFixed(3)}ms '
          'max=${s.maxMillis.toStringAsFixed(3)}ms');
    }
  }

  /// What the editor is doing right now, as plain `name=value` pairs, for the
  /// input log. These are the fields that decide where a key can go and whether
  /// anything can be drawn: if the screen ever freezes again, this says whether
  /// a prompt owned the keyboard, whether the input row had any size, and which
  /// owner the app was in.
  ///
  /// Null values are omitted by [InputLog.format], so a field only appears when
  /// it is meaningful (`chat_prompt_open=true` but `queued_lines` absent).
  Map<String, Object?> currentState() {
    final focused = _focusManager?.focused;
    return {
      // The normal case: a prompt is waiting for you and typing reaches it.
      'chat_prompt_open': _completer != null,
      // A prompt is waiting for a key — a permission question, a gate, or an
      // overlay. Typing answers it and never reaches the chat input.
      'answering_prompt': isReadingKey,
      'prompt_is_global': _inputSession?.globalKeys ??
          (_keyCompleter != null ? _keyCompleterGlobal : null),
      'dialog_queued_keys': _inputSession?._events.length,
      // A second prompt is waiting behind the first (readKey serialization).
      'prompt_serialized': _readKeyTurn != null,
      // Typed while the agent is busy: goes to the queued-message line.
      'typing_while_busy': _queueModeActive,
      'queued_lines': _qCount > 0 ? _qCount : null,
      'held_pastes': _heldPastes.isNotEmpty ? _heldPastes.length : null,
      'paste_overflow': _pending.isNotEmpty ? _pending.length : null,
      'quit_requested': quitRequested,
      'picker_open': _activePicker != null,
      // The other silent trap: a hidden input row paints nowhere.
      'input_row_hidden': screen.input.bounds.isEmpty,
      'focused_panel': focused == null ? 'none' : '${focused.runtimeType}',
      'input_backend': '${_input.runtimeType}',
      'frames_open': screen.openFrames,
      ...?describeState?.call(),
    };
  }

  /// Inject a synthetic input event. Used by the SIGINT handler to deliver
  /// `ControlKey(ControlCode.ctrlC)` so the editor's own logic runs.
  void inject(InputEvent event) => _input.inject(event);

  /// Called by the host's SIGWINCH handler *after* [Screen.resize] has
  /// already laid out the new dimensions. Re-renders the current state.
  void handleResize() {
    if (_completer == null && !_queueModeActive) return;
    if (_queueModeActive) {
      _renderQueueDisplay();
    } else {
      _redraw();
    }
  }

  // -- Input dispatch -----------------------------------------------------

  bool get _exclusivePanelFocused {
    final target = _focusManager?.focused;
    return target is PanelInputTarget &&
        target.inputMode == PanelInputMode.exclusive;
  }

  /// Registered overlays sit above every consumer — exclusive panels, the
  /// chat prompt, cancel monitoring. First active surface to consume wins.
  /// An overlay that only declines still owns the screen against the
  /// background panel (the event must not leak to a panel underneath an
  /// open overlay), but keeps baseline's editor fall-through while a prompt
  /// is armed (line_editor_test: a declining overlay lets typing through).
  ///
  /// This used to live inside [_routeExclusivePanelInput] only, so standing
  /// the panel route down for an armed chat prompt starved the overlays —
  /// keys sailed past them into the cancel monitor (which fired a bogus
  /// cancel AND leaked the key to the focused panel on the way). The gate is
  /// dispatched once, before any consumer that could own the event.
  bool _offerToModals(InputEvent event) {
    var modalActive = false;
    for (final modal in _modals) {
      if (!modal.isActive) continue;
      modalActive = true;
      if (modal.handleEvent(event)) {
        _redraw();
        return true;
      }
    }
    if (!modalActive) return false;
    // With a panel focused the overlay owns the screen — swallow even its
    // unhandled keys (they must not leak to the panel or, worse, into the
    // cancel monitor as a bogus cancel). Without a panel, baseline's
    // fall-through stands: typing reaches the armed prompt/editor (a
    // declining overlay must not blackout the chat input).
    final focused = _focusManager?.focused;
    return _exclusivePanelFocused ||
        (focused is PanelInputTarget &&
            focused.inputMode == PanelInputMode.commands);
  }

  /// Panel-owned input bypasses chat editing, cancellation and app shortcuts.
  /// A readKey still owns the keyboard. Registered overlays are offered the
  /// event before this route runs (see [_offerToModals]).
  ///
  /// The chat prompt outranks an exclusive panel's key claim — but only while
  /// the prompt row is actually visible. That distinction is the whole bug
  /// class: in the field wedge the `> ` row was painted and a panel left
  /// focused from an earlier overlay swallowed every character (the visible
  /// prompt with a dead keyboard). In the coordinator's panel-owned state the
  /// row is deliberately hidden behind a bounds override and the panel is the
  /// legitimate keyboard owner; standing it down there would splatter panel
  /// keys into the hidden editor. See [_promptRowOwnsKeyboard].
  bool _routeExclusivePanelInput(InputEvent event) {
    if (isReadingKey ||
        _promptRowOwnsKeyboard ||
        (_burstTimer != null && event is CharInput) ||
        !_exclusivePanelFocused) {
      return false;
    }
    final fm = _focusManager!;
    _lastEsc = null;
    if (fm.isCycling ||
        (event is ControlKey && event.code == ControlCode.ctrlG)) {
      fm.handleEvent(event);
      _redraw();
    } else {
      // Ownership, rather than the handler's return value, prevents fallback.
      fm.focused!.handleEvent(event);
    }
    return true;
  }

  /// Whether the chat prompt row currently owns the keyboard: a readLine is
  /// armed AND its row is visible on screen. A hidden row (the coordinator's
  /// panel-owned state: bounds override active) means a panel legitimately
  /// owns input — the prompt is paused, not presented.
  bool get _promptRowOwnsKeyboard =>
      _completer != null && !screen.input.bounds.isEmpty;

  /// Whether [event] may bypass the armed prompt row and reach the focused
  /// panel: the mouse wheel AND PgUp/PgDn page the *focused panel's*
  /// scrollback, which stays useful while the prompt waits. Plain arrows stay
  /// prompt-owned (history recall). Without the PgUp/PgDn exception a workflow
  /// or sub-agent panel spawned behind the armed prompt leaves the page keys
  /// dead — they fall into the editor's no-op pageUp/pageDown case and the
  /// transcript never scrolls (tin-SCROLL-PANELS).
  bool _scrollKeysBypassPrompt(InputEvent event) =>
      event is ScrollEvent ||
      (event is ArrowKey &&
          (event.direction == ArrowDirection.pageUp ||
              event.direction == ArrowDirection.pageDown));

  /// A panel explicitly providing commands owns its navigation even while a
  /// conversation draft is visible. Ordinary/exclusive panels retain the
  /// prompt precedence that protects a visible editor from stale focus.
  bool _panelMayTake(InputEvent event) {
    final target = _focusManager?.focused;
    return (target is PanelInputTarget &&
            target.inputMode == PanelInputMode.commands) ||
        !_promptRowOwnsKeyboard ||
        _scrollKeysBypassPrompt(event);
  }

  /// Hide editor-only overlays when a panel takes over the keyboard. Drafts
  /// and command history remain intact for the next conversation focus.
  void suspendSharedInput() {
    _activePicker?.closeState();
    _lastEsc = null;
    screen.input.setBoundsOverride(Rect.empty);
  }

  void _ensureListening() {
    _sub ??= _input.events.listen(_onEvent);
  }

  void _onEvent(InputEvent event) {
    InputLatency.handlerEntered(event);
    _keyCount++;
    KeyHandledBy who;
    try {
      who = _onEventInner(event);
      // An Escape already used to dismiss or cancel is not an Alt/Option
      // prefix. Keep the separate timestamp for the double-Escape gesture.
      if (event is EscapeKey &&
          (who != KeyHandledBy.chatBox || onEscape != null)) {
        _lastEsc = null;
      }
    } finally {
      InputLatency.complete(event);
    }
    InputLog.key(event, who, currentState);
    if (PasteAudit.enabled && event is ControlKey) {
      PasteAudit.log(
          'control=${event.code.name} routed=${who.name} readingKey=$isReadingKey');
    }
  }

  /// Handle [event] and report where it ended up: the chat input, a panel, a
  /// waiting prompt, or nowhere at all. That value is what [InputLog] records,
  /// so a key that does nothing visible can name who took it.
  KeyHandledBy _onEventInner(InputEvent event) {
    if (quitRequested) return KeyHandledBy.nobody;
    if (debugKeys) {
      _log.fine('[keys] event: $event');
    }
    // A Back gesture inside navigation must not prime double-Escape in chat.
    final localBack = event is EscapeKey &&
        (_inputSession?.localEscape == true ||
            (_inputSession == null &&
                _keyCompleter == null &&
                _cancelHandler == null &&
                (_menuBar?.isActive == true ||
                    _activePicker != null ||
                    _searchActive)));
    if (localBack) _lastEsc = null;
    if (event is EscapeKey && !localBack) {
      // A screen-owning dialog (settings, pickers — a non-global input
      // session or readKey) keeps its Escapes: they back its own menus out
      // one level and close it at the top. Global prompts (approvals, gate
      // questions) sit above the conversation, so only they keep the
      // cancel-work-first and double-Esc force-cancel arms in front. The
      // double window still tracks a dialog's Escapes: the dialog may
      // release ownership between two quick presses (a readKey completing
      // synchronously), and the second press must complete the gesture.
      final dialogOwnsKeys = (_inputSession?.globalKeys == false) ||
          (_keyCompleter != null && !_keyCompleterGlobal);
      if (!dialogOwnsKeys) {
        if (onCancelRequest?.call() == true) {
          // A second press after cancellation must not erase the saved draft.
          _lastGlobalEsc = null;
          _lastEsc = null;
          _forceCancelInput(preserveDraft: true, notifyCancellation: false);
          return KeyHandledBy.appShortcut;
        }
      }
      final now = DateTime.now();
      final isDouble = _lastGlobalEsc != null &&
          now.difference(_lastGlobalEsc!) <= _activeDoubleEscWindow;
      _lastGlobalEsc = isDouble ? null : now;
      _lastEsc = isDouble ? null : now;
      if (isDouble && !dialogOwnsKeys) {
        _forceCancelInput();
        return KeyHandledBy.appShortcut;
      }
    } else {
      _lastGlobalEsc = null;
    }
    // Ctrl+C clears the shared input first. With an empty input, it quits.
    // Running work and pending approvals are unaffected by clearing the draft.
    // A quit while a readKey
    // (approval / overlay prompt) is armed completes it with ctrlC so the
    // awaiting code settles as cancelled instead of hanging.
    if (event is ControlKey && event.code == ControlCode.ctrlC) {
      // During reverse-incremental-search, Ctrl+C cancels the search and
      // restores the draft — it never clears or quits.
      if (_searchActive) {
        _cancelSearch();
        _redraw();
        return KeyHandledBy.chatBox;
      }
      // A paste held behind an approval is still a draft. The first Ctrl+C
      // discards it; it must not quit or answer the approval.
      final hasDraft = _heldPastes.isNotEmpty ||
          (_inputSession?.heldPastes.isNotEmpty ?? false) ||
          (_queueModeActive
              ? _qEdit.buffer.isNotEmpty
              : _edit.buffer.isNotEmpty);
      if (hasDraft) {
        _activePicker?.closeState();
        _lastEsc = null;
        _capturedDraft = null;
        _heldPastes.clear();
        _inputSession?.heldPastes.clear();
        if (_queueModeActive) {
          _qEdit = const TextLineInput();
          _renderQueueDisplay();
          return KeyHandledBy.queuedInput;
        }
        _edit = _edit.clear().resetNavigation();
        _redraw();
        return KeyHandledBy.chatBox;
      }
      _quitNow();
      return KeyHandledBy.quit;
    }
    // Registered overlays sit above every consumer below this line —
    // exclusive panels, an armed prompt, cancel monitoring.
    // Ctrl+C itself stays clear/quit property (see above).
    if (_offerToModals(event)) return KeyHandledBy.modal;
    if (_inputSession case final session?) {
      if (session.globalKeys && !localBack && _handleFocusRingKeys(event)) {
        return KeyHandledBy.focusRing;
      }
      if (session.globalKeys &&
          session.panelNavigation &&
          !_exclusivePanelFocused &&
          (event is ArrowKey || event is ScrollEvent) &&
          (_focusManager?.focused?.handleEvent(event) ?? false)) {
        return KeyHandledBy.panel;
      }
      if (event is PasteInput && !session.acceptPaste) {
        session.heldPastes.add(event);
        return KeyHandledBy.heldPaste;
      }
      session.add(event);
      if (event is EscapeKey) {
        _lastEsc = null;
        if (session.releaseOnEscape) session.release();
      }
      return KeyHandledBy.openPrompt;
    }
    if (_routeExclusivePanelInput(event)) return KeyHandledBy.panel;
    if (_keyCompleterGlobal && !_keyAcceptsPaste && event is PasteInput) {
      // tin-w8dl: a paste arriving while a GLOBAL readKey (approval / gate
      // prompt) is armed must not land in the editor buffer underneath the
      // prompt — the user's next Enter then answers the prompt and the paste
      // is stranded with no Enter left to submit it. An existing draft stays in the
      // editor while the approval owns answer keys. Held, never dropped;
      // delivered through the full pipeline once the prompt resolves (a
      // chained prompt re-arms first and simply re-holds).
      //
      // Scoped to global readKeys only: a non-global readKey (an overlay
      // that owns the screen) keeps the long-pinned behavior of pasting
      // straight into the buffer (see line_editor_test's 'paste burst flush
      // never answers a readKey').
      _heldPastes.add(event);
      if (PasteAudit.enabled) {
        PasteAudit.log(
          'PasteInput HELD while global readKey armed '
          '(held=${_heldPastes.length})',
        );
      }
      return KeyHandledBy.heldPaste;
    }
    if (_keyCompleter != null &&
        (event is! PasteInput || !_keyCompleterGlobal || _keyAcceptsPaste)) {
      // A non-global readKey is an overlay that owns the screen (settings,
      // prompts, spawn, pickers) — a paste belongs to ITS focused text field,
      // not the conversation buffer hidden underneath, so it answers the
      // readKey like any typed char. Global readKeys only receive pastes when
      // their current text field explicitly opts in; choices hold them above.
      // A global readKey (an approval or gate prompt) still yields to the
      // focus ring: Ctrl+G/Ctrl+W cycle panels, and while cycling the ring is
      // modal over every key. Consumed here, the key never answers the prompt
      // — pre-fix, Ctrl+G at an open approval landed in the prompt's readKey
      // and answered it as a deny (tin-c5nw).
      if (_keyCompleterGlobal && _handleFocusRingKeys(event)) {
        return KeyHandledBy.focusRing;
      }
      // The prompt owns answer keys, even on a read-only panel. Only
      // navigation is offered to the focused view while an approval is open.
      if (_keyCompleterGlobal &&
          _keyPanelNavigation &&
          !_exclusivePanelFocused &&
          (event is ArrowKey || event is ScrollEvent) &&
          (_focusManager?.focused?.handleEvent(event) ?? false)) {
        return KeyHandledBy.panel;
      }
      final c = _keyCompleter!;
      _keyCompleter = null;
      // A form consumed Escape as dismissal. It is no longer an Alt/Option
      // prefix for the next conversation keystroke after the form closes.
      if (event is EscapeKey) _lastEsc = null;
      if (PasteAudit.enabled) {
        PasteAudit.log(
          'readKey ANSWERED by $event (global=$_keyCompleterGlobal)',
        );
      }
      // Legacy readers retain a short typing burst. Dialogs use input sessions.
      _burstForm = event is! EscapeKey && !_keyCompleterGlobal;
      c.complete(event);
      // After completing a readKey, open a short burst window during which
      // overflow CharInput events (from a paste) are queued rather than
      // dispatched to the editor buffer. The window is well below normal
      // typing speed (~30ms between keystrokes) so only paste bursts are
      // intercepted.
      _burstTimer?.cancel();
      // Escape dismisses a form. Text immediately following it belongs to
      // the conversation draft, not a subsequent approval read.
      _burstTimer = event is EscapeKey
          ? null
          : Timer(
              Duration(milliseconds: _burstWindowMs), () => _burstTimer = null);
      _scheduleHeldPasteDelivery();
      return KeyHandledBy.openPrompt;
    }
    // A screen-owning form must retain controls as well as text between key
    // reads. Slow rendering can batch a filter and its next navigation/reset
    // key together; dropping that control leaves a visible menu unresponsive.
    // This compatibility path is used only by legacy single-key readers.
    if (_burstTimer != null &&
        event is! EscapeKey &&
        (event is CharInput || _burstForm)) {
      _pending.add(event);
      if (PasteAudit.enabled && _pending.length == 1) {
        PasteAudit.log(
          'overflow CharInput queued to _pending (first; window open)',
        );
      }
      return KeyHandledBy.pasteOverflow;
    }
    for (final shortcut in _shortcuts.toList().reversed) {
      if (shortcut(event)) return KeyHandledBy.appShortcut;
    }
    if (_cancelHandler != null) {
      if (_handleFocusRingKeys(event)) return KeyHandledBy.focusRing;
      // Same stand-down as everywhere else: with the visible prompt row on
      // the keyboard the panel is off the input path — except the scroll
      // keys (wheel + PgUp/PgDn page the focused panel's transcript), whose
      // keys belong to the queue/cancel machinery below.
      if (_panelMayTake(event) &&
          (_focusManager?.focused?.handleEvent(event) ?? false)) {
        return KeyHandledBy.panel;
      }
      // Ctrl+C never reaches here (the quit gate consumes it first); the
      // monitor is Esc-driven now — cancel is Esc's job. In queue mode the
      // ESC is the queue's first: it clears queued text, and only cancels
      // once the buffer is already empty.
      if (event is EscapeKey && _queueModeActive) {
        _handleQueueEvent(event);
      } else if (event is EscapeKey) {
        _cancelHandler!();
      } else if (_queueModeActive) {
        _handleQueueEvent(event);
      }
      return KeyHandledBy.queuedInput;
    }
    // Standalone ESC dismisses an open picker without firing escape logic.
    final openPicker = _activePicker;
    if (openPicker != null &&
        _menuBar?.isActive != true &&
        event is EscapeKey) {
      openPicker.closeState();
      _redraw();
      return KeyHandledBy.modal;
    }

    if (PasteAudit.enabled && event is PasteInput) {
      PasteAudit.log(
        'PasteInput dispatched: chars='
        '${event.text.length} readKeyArmed=${_keyCompleter != null} '
        'queueMode=$_queueModeActive editing=${_completer != null}',
      );
    }
    return _dispatchEvent(event);
  }

  void _forceCancelInput(
      {bool preserveDraft = false, bool notifyCancellation = true}) {
    _inputSession?.dispose();
    // Release both the current prompt and readers queued behind it. A new
    // prompt belongs to a new cancellation generation.
    final reads = _cancelKeyReads;
    _cancelKeyReads = Completer<void>();
    reads.complete();
    final key = _keyCompleter;
    _keyCompleter = null;
    _keyCompleterGlobal = false;
    key?.complete(EscapeKey());
    _restoreKeyMonitor?.call();
    _burstTimer?.cancel();
    _burstTimer = null;
    _pending.clear();
    _burstForm = false;
    if (!preserveDraft) _heldPastes.clear();
    _activePicker?.closeState();
    for (final modal in _modals.toList()) {
      if (modal.isActive) modal.handleEvent(EscapeKey());
    }
    _menuBar?.deactivate();
    _focusManager?.cancel();
    _focusManager?.returnHome();
    if (!preserveDraft) {
      _edit = _edit.clear().resetNavigation();
      _capturedDraft = null;
      _qEdit = const TextLineInput();
    }
    if (notifyCancellation) {
      if (onDoubleEscape != null) {
        onDoubleEscape!();
      } else {
        _cancelHandler?.call();
      }
    }
    if (preserveDraft) _scheduleHeldPasteDelivery();
    _redraw();
  }

  int _pendingChars() =>
      _pending.fold(0, (n, e) => n + (e is CharInput ? e.text.length : 0));

  /// macOS Option+Arrow fallback. When ESC arrived as a standalone event and a
  /// letter follows within 150ms, treat the pair as an Alt+letter word-motion
  /// shortcut instead of literal text. Returns true when consumed.
  bool _handleEscFollowUp(InputEvent event) {
    if (_lastEsc == null) return false;
    // EscapeKey is the editor's own concern (double-Esc clear), not a macOS
    // Option+letter follow-up — defer to the EscapeKey case in _dispatchEvent.
    // Without this guard the second Esc of a double-Esc would null _lastEsc
    // here, so the 450ms window would never see a pair and the buffer wouldn't
    // clear.
    if (event is EscapeKey) return false;
    final age = DateTime.now().difference(_lastEsc!);
    if (age > const Duration(milliseconds: 150)) return false;
    // Consumed — clear the Esc timestamp so subsequent chars type normally.
    _lastEsc = null;
    switch (event) {
      case CharInput(:final text):
        final ch = text.codeUnitAt(0);
        switch (ch) {
          case 0x62: // b → word left
            _edit = _edit.moveWordLeft();
            _redraw();
            return true;
          case 0x66: // f → word right
            _edit = _edit.moveWordRight();
            _redraw();
            return true;
          case 0x64: // d → delete word forward
            _edit = _edit.killWordForward();
            _redraw();
            return true;
        }
      case ControlKey(:final code) when code == ControlCode.backspace:
        // ESC then backspace → delete word backward.
        _edit = _edit.killWordBackward();
        _redraw();
        return true;
      default:
        break;
    }
    return false;
  }

  /// Offer [event] to the focus ring — steps 2 and 3 of [_dispatchEvent], the
  /// global navigation layer. True when the ring consumed it (engaged or moved
  /// cycling, or Esc returned focus home), meaning no other surface — a
  /// focused panel, the editor, or an armed global [readKey] — should see it.
  bool _handleFocusRingKeys(InputEvent event) {
    // The maximize toggle outranks the ring here too: an armed global readKey
    // (an approval prompt) yields focus-layer keys to this seam, so Ctrl+O
    // must work there — otherwise it would answer the prompt instead.
    if (_handleMaximizeToggle(event)) return true;
    // Ctrl+X rides at the same rank: closing a panel is window management, so
    // the gesture must work while an armed readKey (prompt/approval) owns the
    // keyboard — the seam gates events by armed state, and this hook declines
    // when no closable panel is focused.
    if (_handleClosePanel(event)) return true;
    if (_handleRawView(event)) return true;
    if (_handlePlanToggle(event)) return true;
    if (_handleBlockCursor(event)) return true;
    final fm = _focusManager;
    if (fm == null) return false;
    // Not cycling, the ring only claims its entry keys (Ctrl+G/Ctrl+W) and
    // Esc-return-home; everything else falls through (returns false).
    if (fm.handleEvent(event)) {
      _redraw();
      return true;
    }
    return false;
  }

  /// Enter reverse-incremental-search from the idle prompt. The search runs
  /// over the editor's history ([TextLineInput.history]); the draft itself is
  /// left untouched, so cancelling is a pure state reset that restores it.
  void _startSearch() {
    _searchActive = true;
    _searchQuery = '';
    _searchIndex = -1;
    _searchMatch = null;
    _searchFailed = false;
  }

  /// Leave search and restore the pre-search draft.
  void _cancelSearch() {
    _searchActive = false;
    _searchQuery = '';
    _searchIndex = -1;
    _searchMatch = null;
    _searchFailed = false;
  }

  /// Accept the current match into the buffer (editable, not yet submitted),
  /// or restore the draft when there is no match.
  void _acceptSearch() {
    final match = _searchMatch;
    if (match != null) {
      _edit = _edit.loadState(match, match.length).resetNavigation();
    }
    _cancelSearch();
  }

  /// Search history backwards for the most recent line containing
  /// [_searchQuery]. With [repeat] (pressing Ctrl-R again) the search begins
  /// above the current match to find an older one; otherwise it restarts from
  /// the newest entry.
  void _computeSearchMatch({required bool repeat}) {
    _searchMatch = null;
    _searchFailed = false;
    if (_searchQuery.isEmpty) {
      _searchIndex = -1;
      return;
    }
    final hist = _edit.history;
    final from =
        (repeat && _searchIndex >= 0) ? _searchIndex - 1 : hist.length - 1;
    for (var i = from; i >= 0; i--) {
      if (hist[i].contains(_searchQuery)) {
        _searchIndex = i;
        _searchMatch = hist[i];
        return;
      }
    }
    _searchIndex = -1;
    _searchFailed = true;
  }

  /// Render the reverse-search prompt: an indicator, the query, and the
  /// current match as the buffer.
  void _renderSearch() {
    final prefix = _searchFailed ? 'No match' : 'History';
    final keys = navigationHints((screen.input.bounds.width - 25).clamp(8, 80),
        action: 'Enter use', extra: ['Ctrl+R older']);
    final text = _searchMatch ?? '';
    screen.input.render(
      prompt: '$prefix [$keys] $_searchQuery: ',
      buffer: text,
      cursor: text.length,
    );
  }

  /// Dispatch for the reverse-search mode. Handles query typing, Ctrl-R for
  /// older matches, Enter to accept, and Esc/Ctrl-C to cancel. Everything not
  /// handled is ignored (arrow keys, tabs, etc.) so the search keeps the
  /// keyboard.
  KeyHandledBy _handleSearchEvent(InputEvent event) {
    switch (event) {
      case CharInput(:final text):
        _searchQuery += text;
        _searchIndex = -1;
        _computeSearchMatch(repeat: false);
      case ControlKey(:final code):
        switch (code) {
          case ControlCode.ctrlR:
            _computeSearchMatch(repeat: true);
          case ControlCode.enter:
            _acceptSearch();
            _redraw();
            return KeyHandledBy.chatBox;
          case ControlCode.backspace:
            if (_searchQuery.isNotEmpty) {
              _searchQuery = _searchQuery.substring(0, _searchQuery.length - 1);
            }
            if (_searchQuery.isEmpty) {
              // Backspacing to an empty query exits the search (readline).
              _cancelSearch();
              _redraw();
              return KeyHandledBy.chatBox;
            }
            _searchIndex = -1;
            _computeSearchMatch(repeat: false);
          case ControlCode.ctrlC:
            _cancelSearch();
            _redraw();
            return KeyHandledBy.chatBox;
          default:
            break;
        }
      case EscapeKey():
        _cancelSearch();
        _redraw();
        return KeyHandledBy.chatBox;
      case PasteInput():
      case ArrowKey():
      case EditingKey():
      case AltKey():
      case FunctionKey():
      case UnknownEscape():
      case MouseEvent():
      case ScrollEvent():
        break;
    }
    _renderSearch();
    return KeyHandledBy.chatBox;
  }

  /// The Ctrl+O maximize toggle, shared by every input path: normal dispatch,
  /// the armed-global-readKey seam, and queue mode. True when the hook
  /// consumed the key (a panel was maximized).
  bool _handleMaximizeToggle(InputEvent event) {
    final maximize = onMaximizeToggle;
    if (maximize == null) return false;
    if (event is! ControlKey || event.code != ControlCode.ctrlO) return false;
    if (!maximize()) return false;
    _redraw();
    return true;
  }

  /// The Ctrl+R app hook (tina: raw-markdown viewer), at the same dispatch
  /// rank as the maximize toggle. True when the hook consumed the key.
  bool _handleRawView(InputEvent event) {
    final rawView = onRawView;
    if (rawView == null) return false;
    if (event is! ControlKey || event.code != ControlCode.ctrlR) return false;
    if (!rawView()) return false;
    _redraw();
    return true;
  }

  /// The Ctrl+P app hook (tina: plan overlay toggle), at the same dispatch
  /// rank as the maximize/raw-view hooks. True when the hook consumed the key.
  bool _handlePlanToggle(InputEvent event) {
    final planToggle = onPlanToggle;
    if (planToggle == null) return false;
    if (event is! ControlKey || event.code != ControlCode.ctrlP) return false;
    if (!planToggle()) return false;
    _redraw();
    return true;
  }

  /// The Ctrl+B app hook, at the same dispatch rank as the raw-view hook.
  bool _handleBlockCursor(InputEvent event) {
    final cursor = onBlockCursor;
    if (cursor == null) return false;
    if (event is! ControlKey || event.code != ControlCode.ctrlB) return false;
    if (!cursor()) return false;
    _redraw();
    return true;
  }

  /// The Ctrl+X app hook (tina: close the focused panel), at the same
  /// dispatch rank as the block-cursor hook. True when the hook consumed
  /// the key (a closable panel was focused and closed).
  bool _handleClosePanel(InputEvent event) {
    final closePanel = onClosePanel;
    if (closePanel == null) return false;
    if (event is! ControlKey || event.code != ControlCode.ctrlX) return false;
    if (!closePanel()) return false;
    _redraw();
    return true;
  }

  /// The Shift+Tab app hook (tina: permission-mode cycling), at the same
  /// dispatch rank as the maximize toggle. True when the hook consumed the
  /// key.
  bool _handleBackTab(InputEvent event) {
    final backTab = onBackTab;
    if (backTab == null) return false;
    if (event is! ControlKey || event.code != ControlCode.backtab) return false;
    if (!backTab()) return false;
    _redraw();
    return true;
  }

  KeyHandledBy _dispatchEvent(InputEvent event) {
    // Held pastes also enter here after a prompt releases input ownership.
    // Registered overlays were offered the event once, at the top of
    // [_onEventInner] (see [_offerToModals]) — the single dispatch point, so
    // this path must not offer again.
    if (_routeExclusivePanelInput(event)) return KeyHandledBy.panel;
    if (debugKeys) {
      _log.fine('[keys] event: $event');
    }
    // Reverse-incremental-search captures every key once active (entered via
    // Ctrl+R below). It sits ahead of the app-shortcut hooks so a focused
    // search can't be hijacked by maximize/panel shortcuts.
    if (_searchActive) return _handleSearchEvent(event);
    // 2. Ctrl+O: the app's panel-maximize toggle. Ahead of the focus
    //    ring so it fires both while cycling (the highlighted panel) and on
    //    the focused panel. The hook decides whether a panel qualifies.
    if (_handleMaximizeToggle(event)) {
      return KeyHandledBy.appShortcut;
    }
    // Ctrl+R rides at the same rank (the app's raw-view overlay opens from
    // any focus), and Ctrl+B with it (the block cursor).
    if (_handleRawView(event)) {
      return KeyHandledBy.appShortcut;
    }
    // Ctrl+P rides at the same rank (the plan overlay toggles from any
    // focus).
    if (_handlePlanToggle(event)) {
      return KeyHandledBy.appShortcut;
    }
    if (_handleBlockCursor(event)) {
      return KeyHandledBy.appShortcut;
    }
    // Ctrl+X rides at the same rank (the app closes the focused panel from
    // any focus).
    if (_handleClosePanel(event)) {
      return KeyHandledBy.appShortcut;
    }
    // Shift+Tab rides at the same rank (the app cycles permission modes from
    // any focus).
    if (_focusManager?.isCycling != true && _handleBackTab(event)) {
      return KeyHandledBy.appShortcut;
    }
    // 3. Modal cycling: the focus manager owns all keys (arrows/Tab move the
    //    highlight, Enter commits, Esc cancels). Nothing reaches a panel.
    if (_focusManager != null && _focusManager!.isCycling) {
      _focusManager!.handleEvent(event);
      _redraw();
      return KeyHandledBy.focusRing;
    }
    // The topmost surface owns Back and paging, even above a chat
    // panel that also handles scrollback or a non-home focus target.
    if (_menuBar?.isOpen == true && event is EscapeKey) {
      _menuBar!.handleEvent(event);
      return KeyHandledBy.menu;
    }
    if (_activePicker case final picker? when _menuBar?.isActive != true) {
      if (event is ArrowKey &&
          (event.direction == ArrowDirection.pageUp ||
              event.direction == ArrowDirection.pageDown)) {
        picker.page(down: event.direction == ArrowDirection.pageDown);
        return KeyHandledBy.chatBox;
      }
    }
    // 4. Esc / entry keys: engage cycling or return home. Returns false when
    //    already home, so the editor's double-Esc clear runs in the switch.
    if (_focusManager != null && _focusManager!.handleEvent(event)) {
      _redraw();
      return KeyHandledBy.focusRing;
    }
    // 5. Menu bar — F10/Alt activation (from any focus) and arrow navigation
    //    when the menu is the focused panel.
    if (_menuBar != null && _menuBar!.handleEvent(event)) {
      _redraw();
      return KeyHandledBy.menu;
    }
    // 6. The focused panel handles the event (chat declines → editor; info
    //    swallows) — unless the chat prompt is armed: the visible `> ` row
    //    owns the keyboard then, exactly as in [_routeExclusivePanelInput].
    //    Pre-fix, a panel left focused by an earlier overlay swallowed every
    //    character under the armed prompt (the field wedge: the screen is
    //    back after a resize but typing goes nowhere). Scroll keys stay
    //    panel-owned — wheel AND PgUp/PgDn scroll the focused panel's
    //    scrollback while the prompt waits (the editor's own page keys are a
    //    no-op, so the old gate just dropped them: panels spawned behind an
    //    armed prompt never scrolled).
    final focused = _focusManager?.focused;
    if (_panelMayTake(event) && focused != null && focused.handleEvent(event)) {
      return KeyHandledBy.panel;
    }
    // macOS Option+Arrow fallback: ESC and the letter arrive in separate
    // stdin chunks. When EscapeKey was just received, intercept b/f/d as
    // word-motion and backspace as delete-word-backward.
    if (_handleEscFollowUp(event)) return KeyHandledBy.chatBox;

    // Ownerless keyboard: no [readLine] is armed (the caller is mid-dispatch
    // — e.g. /compact awaiting its LLM summarization), no [readKey] holds the
    // stream, and queue mode is off. The steps above stay live so modals,
    // panel cycling and menu keys keep working, but chat editing must not
    // run: its mutations would land in _edit and be painted, while [isEditing]
    // is false and the next [readLine] clears the buffer (see its doc) —
    // silently wiping text the user just watched themselves type (tin-y27w).
    // Escape is deliberately left through: with neither onEscape nor
    // onDoubleEscape wired it only reaches the double-Esc clear, which is a
    // no-op on an untouched buffer; when those hooks are wired, cancel must
    // keep working mid-dispatch.
    final ownerless = _completer == null && !_queueModeActive && !isReadingKey;
    if (ownerless &&
        (event is CharInput ||
            event is PasteInput ||
            event is ArrowKey ||
            event is EditingKey ||
            event is AltKey ||
            event is ControlKey)) {
      return KeyHandledBy.nobody;
    }

    switch (event) {
      // The mouse wheel is routed to the focused panel's scrollback (it had
      // first claim above); an unclaimed wheel is dropped, never typed.
      case MouseEvent():
      case ScrollEvent():
        return KeyHandledBy.nobody;
      case CharInput(:final text):
        final code = text.codeUnitAt(0);
        final trigger = _activePicker == null
            ? _pickerForTrigger(code, _edit.buffer, _edit.cursor)
            : null;
        if (trigger != null) {
          _edit = _edit.insert(text);
          trigger.open(_edit.cursor - 1);
          _redraw();
          // Fire-and-forget; refresh schedules its own redraw.
          unawaited(trigger.refresh(_edit.buffer, _edit.cursor));
        } else {
          _edit = _edit.insert(text);
          _redraw();
          final active = _activePicker;
          if (active != null) {
            unawaited(active.refresh(_edit.buffer, _edit.cursor));
          }
        }

      case ControlKey(:final code):
        switch (code) {
          case ControlCode.ctrlC:
          // Unreachable: _onEventInner handles Ctrl+C before dispatch
          // (clear draft or quit).
          case ControlCode.ctrlD:
            if (_edit.buffer.isEmpty) {
              _complete(null);
            } else {
              _edit = _edit.deleteForward();
              _redraw();
            }
          case ControlCode.enter:
            final enterActive = _activePicker;
            if (enterActive != null) {
              final wasCommand = identical(enterActive, _commandPicker);
              _acceptPicker(enterActive);
              if (wasCommand) {
                // Accepting a command replaces the buffer with the command
                // text. Submit immediately — no second Enter needed.
                final result = _edit.buffer;
                _edit = _edit.addHistory(result).clear().resetNavigation();
                _redraw();
                _complete(result);
              }
              return KeyHandledBy.chatBox;
            }
            final result = _edit.buffer;
            // Clear immediately: the submitted line must not sit in the input
            // region while the command's dispatch runs (a /index confirm +
            // fleet run can take minutes). The next readLine clears anyway;
            // clearing here makes the window invisible.
            // readLines keeps this editor armed across submissions, so reset
            // recall here rather than waiting for another readLine call.
            _edit = _edit.addHistory(result).clear().resetNavigation();
            // Repaint now: clearing state alone leaves the old text as stale
            // pixels whenever dispatch is slow (e.g. /compact summarizes
            // through an LLM call) — the next readLine's repaint only lands
            // after that await returns.
            _redraw();
            _complete(result);
          case ControlCode.tab:
            final tabActive = _activePicker;
            if (tabActive != null) {
              _acceptPicker(tabActive);
            } else if (commandProvider != null &&
                _edit.buffer.startsWith('/')) {
              _commandPicker.open(0);
              unawaited(_commandPicker.refresh(_edit.buffer, _edit.cursor));
            } else {
              _openBangCompletion();
            }
          case ControlCode.backspace:
            _edit = _edit.backspace();
            final bsActive = _activePicker;
            if (bsActive != null && _edit.cursor <= bsActive.anchor) {
              bsActive.closeState();
            }
            _redraw();
            final bsStillActive = _activePicker;
            if (bsStillActive != null) {
              unawaited(bsStillActive.refresh(_edit.buffer, _edit.cursor));
            }
          case ControlCode.ctrlL:
            screen.clearChat();
            _redraw();
            screen.refresh();
          case ControlCode.ctrlR:
            // Reverse-incremental-search: starts on Ctrl+R from the prompt.
            // The onRawView app hook has first claim (handled above in
            // `_dispatchEvent`); when an app has bound it, Ctrl+R belongs to
            // that hook whether it consumes or declines, and no search opens.
            if (onRawView == null) {
              _startSearch();
              _renderSearch();
            }
          case ControlCode.ctrlB:
          case ControlCode.ctrlW:
          case ControlCode.ctrlG:
          case ControlCode.ctrlS:
          case ControlCode.ctrlO:
          case ControlCode.ctrlP:
          case ControlCode.ctrlX:
          case ControlCode.backtab:
            // Handled upstream by FocusManager when a panel exists; when no
            // panel is registered they fall through to here as a no-op.
            // ctrlS ("save") is consumed by the prompts overlay's readKey loop;
            // at the chat prompt it's a no-op. ctrlO (maximize) is consumed by
            // the onMaximizeToggle hook, ctrlP by
            // onPlanToggle, ctrlX by onClosePanel — a fall-through means
            // nothing qualified, so they are no-ops too. backtab (Shift+Tab)
            // is consumed by the onBackTab hook; a fall-through (no hook, or
            // it declined) drops the key — backtab never types.
            break;
        }

      case ArrowKey ev:
        final direction = ev.direction;
        final arrowActive = _activePicker;
        if (arrowActive != null) {
          switch (direction) {
            case ArrowDirection.up:
              arrowActive.navigateUp();
              return KeyHandledBy.chatBox;
            case ArrowDirection.down:
              arrowActive.navigateDown();
              return KeyHandledBy.chatBox;
            case ArrowDirection.left:
            case ArrowDirection.right:
              arrowActive.closeState();
            case ArrowDirection.pageUp:
            case ArrowDirection.pageDown:
              break;
          }
        }
        final isWord = ev.hasCtrl || ev.hasAlt;
        switch (direction) {
          case ArrowDirection.up:
            _activePicker?.closeState();
            _edit = _edit.historyUp();
            _redraw();
          case ArrowDirection.down:
            _activePicker?.closeState();
            _edit = _edit.historyDown();
            _redraw();
          case ArrowDirection.left:
            _edit = isWord ? _edit.moveWordLeft() : _edit.moveLeft();
            _redraw();
          case ArrowDirection.right:
            _edit = isWord ? _edit.moveWordRight() : _edit.moveRight();
            _redraw();
          case ArrowDirection.pageUp:
          case ArrowDirection.pageDown:
            break;
        }

      case EditingKey(:final action):
        _activePicker?.closeState();
        switch (action) {
          case EditingAction.home:
            _edit = _edit.moveHome();
            _redraw();
          case EditingAction.end:
            _edit = _edit.moveEnd();
            _redraw();
          case EditingAction.delete:
            _edit = _edit.deleteForward();
            _redraw();
          case EditingAction.killToEnd:
            _edit = _edit.killToEnd();
            _redraw();
          case EditingAction.killToStart:
            _edit = _edit.killToStart();
            _redraw();
          case EditingAction.deleteWordBackward:
            _edit = _edit.killWordBackward();
            _redraw();
          case EditingAction.deleteWordForward:
            _edit = _edit.killWordForward();
            _redraw();
        }

      case EscapeKey():
        onEscape?.call();
      case AltKey(:final letter):
        if (onAltKey?.call(AltKey(letter)) ?? false) {
          return KeyHandledBy.appShortcut;
        }
        switch (letter) {
          case 0x62 /* b */ :
            _edit = _edit.moveWordLeft();
            _redraw();
          case 0x64 /* d */ :
            _edit = _edit.killWordForward();
            _redraw();
          case 0x66 /* f */ :
            _edit = _edit.moveWordRight();
            _redraw();
        }
      case UnknownEscape():
      case FunctionKey():
        break;
      case PasteInput(:final text):
        // A paste is an atomic token: dismiss any overlay, then record the
        // real text with a placeholder span. Submit still sends the real text.
        _activePicker?.closeState();
        _edit = _edit.addPaste(text);
        _redraw();
    }
    return KeyHandledBy.chatBox;
  }

  /// Whichever completion picker is currently open (at most one — `/` triggers
  /// at column 0, `@` mid-text), or null when neither is.
  CompletionPicker? get _activePicker {
    if (_picker.isActive) return _picker;
    if (_commandPicker.isActive) return _commandPicker;
    if (_bangPicker.isActive) return _bangPicker;
    return null;
  }

  /// The picker that should open for [code] at the current buffer position, or
  /// null if none matches. Only consulted when no picker is already active.
  CompletionPicker? _pickerForTrigger(int code, String buffer, int cursor) {
    if (_picker.shouldTrigger(code, buffer, cursor)) return _picker;
    if (_commandPicker.shouldTrigger(code, buffer, cursor)) {
      return _commandPicker;
    }
    return null;
  }

  /// Tab on a `!`-mode (shell passthrough) line: open the bang picker over
  /// the word the cursor sits in. The first word after the `!` completes
  /// command names; later words complete file paths. The anchor is the
  /// character before the word (the `!` itself for the command word), so
  /// acceptance replaces exactly that word — the picker's trailing-space
  /// suffix restores the separator the anchor consumed.
  bool _openBangCompletion() {
    final bang = bangCompletion;
    if (bang == null) return false;
    final line = _edit.buffer;
    final at = bangWordAtCursor(line, _edit.cursor);
    if (at == null) return false;
    _bangPicker.provider = at.isCommandWord ? bang.commands : bang.paths;
    // The anchor is one character before the word: the `!` itself for the
    // command word (the source re-supplies it) or the word separator for
    // later words (restored here, since path results are bare).
    _bangPicker.acceptPrefix = at.isCommandWord ? '' : ' ';
    _bangPicker.open(at.word.start - 1);
    _redraw();
    // Fire-and-forget; refresh schedules its own redraw.
    unawaited(_bangPicker.refresh(_edit.buffer, _edit.cursor));
    return true;
  }

  void _acceptPicker(CompletionPicker picker) {
    final result = picker.accept(_edit.buffer, _edit.cursor);
    if (result == null) {
      picker.closeState();
      _redraw();
      return;
    }
    _edit = _edit.replaceRange(result.start, result.end, result.text);
    picker.closeState();
    _redraw();
  }

  // -- Render -------------------------------------------------------------

  void _redraw() {
    InputLatency.stage(LatencyStage.bufferMutated);
    _renderDraft(_edit);
  }

  void _renderDraft(TextLineInput edit) {
    final display = edit.display(
        hiddenPrefixLength: hiddenInputPrefixLength?.call(edit.buffer) ?? 0);
    screen.input.render(
      prompt: _currentPrompt,
      buffer: display.buffer,
      cursor: display.cursor,
    );
  }

  void _complete(String? result) {
    if (result != null && _lineSink != null) {
      _lineSink!(result);
      return;
    }
    final c = _completer;
    _completer = null;
    c?.complete(result);
  }

  /// Settle every pending read as cancelled, reset
  /// transient editor state, and complete a pending [readLine] with null so
  /// the controller's REPL loop unwinds into its exit path. An armed readKey
  /// (an approval/overlay prompt) resolves with the ctrlC event — its owner
  /// sees a cancelled prompt instead of hanging. Queue-mode scratch state is
  /// cleared too; a live turn underneath keeps running and is torn down by
  /// the controller's shutdown, not here.
  void _quitNow() {
    if (quitRequested) return;
    _quit.complete();
    _cancelKeyReads.complete();
    _inputSession?.dispose();
    _lastEsc = null;
    _activePicker?.closeState();
    final key = _keyCompleter;
    _keyCompleter = null;
    _keyCompleterGlobal = false;
    key?.complete(ControlKey(ControlCode.ctrlC));
    _complete(null);
    _edit = _edit.clear().resetNavigation();
    _capturedDraft = null;
    _qEdit = const TextLineInput();
    // Nothing pending may surface after the quit: held pastes and burst
    // overflow would otherwise dispatch into a dead readLine and repaint the
    // input row during teardown.
    _heldPastes.clear();
    _pending.clear();
    _burstTimer?.cancel();
    _burstTimer = null;
    _redraw();
  }

  // -- Queue mode ---------------------------------------------------------

  void _handleQueueEvent(InputEvent event) {
    switch (event) {
      case MouseEvent():
      case ScrollEvent():
        return; // the wheel never drives queue/command history.
      case EscapeKey():
        if (_qEdit.buffer.isNotEmpty) {
          _qEdit = const TextLineInput();
          _renderQueueDisplay();
        } else {
          _cancelHandler!();
        }
      case ControlKey(:final code):
        switch (code) {
          case ControlCode.enter:
            if (_qEdit.buffer.isNotEmpty) {
              _onQueueSubmit!(_qEdit.buffer);
              _qCount++;
            }
            _qEdit = const TextLineInput();
            _renderQueueDisplay();
          case ControlCode.backspace:
            _qEdit = _qEdit.backspace();
            _renderQueueDisplay();
          case ControlCode.ctrlL:
            // Ctrl+L clears the transcript mid-turn exactly as it does at the
            // idle prompt (see the prompt-mode case above). It used to be
            // grouped with the no-ops below, which made the one key a user
            // presses when output floods the screen — "this looks stuck" — the
            // one key that stopped working while a turn was running. Only the
            // chat area is erased: the queue buffer, the queued count and the
            // turn itself are untouched.
            screen.clearChat();
            _renderQueueDisplay();
            screen.refresh();
          case ControlCode.tab:
          case ControlCode.ctrlD:
          case ControlCode.ctrlW:
          case ControlCode.ctrlG:
          case ControlCode.ctrlS:
          case ControlCode.ctrlO:
          case ControlCode.ctrlR:
          case ControlCode.ctrlP:
          case ControlCode.ctrlB:
          case ControlCode.ctrlX:
            // The maximize toggle works in queue mode too — maximizing a
            // panel to watch a running agent is a primary use case. Same for
            // the raw-view overlay, the plan overlay and the block cursor:
            // reading output while a turn runs is exactly when you want them.
            // Ctrl+X rides along: closing a finished sub-agent's panel while
            // the main turn keeps streaming is the gesture's main use.
            _handleMaximizeToggle(event);
            _handleRawView(event);
            _handlePlanToggle(event);
            _handleBlockCursor(event);
            _handleClosePanel(event);
            break;
          case ControlCode.backtab:
            // Shift+Tab's mode cycling also works mid-turn: flipping the
            // permission mode while an agent runs changes how its NEXT tool
            // call is gated.
            _handleBackTab(event);
            break;
          case ControlCode.ctrlC:
            // Unreachable: the quit gate at the top of _onEventInner
            // consumes Ctrl+C before queue mode can see it.
            break;
        }
      case CharInput(:final text):
        _qEdit = _qEdit.insert(text);
        _renderQueueDisplay();
      case PasteInput(:final text):
        // Queue mode keeps pasted text verbatim without a placeholder span;
        // the display projection still flattens it onto one terminal row.
        _qEdit = _qEdit.insert(text);
        _renderQueueDisplay();
      case ArrowKey ev
          when ev.direction == ArrowDirection.left ||
              ev.direction == ArrowDirection.right:
        // Mid-turn editing is real editing: plain arrows step a character,
        // Ctrl/Alt+Arrow jump a word — same semantics as a live readLine
        // (pre-tin-m8r3 this mode dropped every motion key). Up/down stay
        // inert: queue mode keeps no command history.
        final isWord = ev.hasCtrl || ev.hasAlt;
        _qEdit = ev.direction == ArrowDirection.left
            ? (isWord ? _qEdit.moveWordLeft() : _qEdit.moveLeft())
            : (isWord ? _qEdit.moveWordRight() : _qEdit.moveRight());
        _renderQueueDisplay();
      case ArrowKey():
        // Up/down and page keys: queue mode keeps no command history, so the
        // vertical arrows stay inert (left/right matched the guard above).
        break;
      case EditingKey(:final action):
        // Home/End/Delete/kill keys edit the queued draft exactly as they
        // would a live draft.
        _qEdit = switch (action) {
          EditingAction.home => _qEdit.moveHome(),
          EditingAction.end => _qEdit.moveEnd(),
          EditingAction.delete => _qEdit.deleteForward(),
          EditingAction.killToEnd => _qEdit.killToEnd(),
          EditingAction.killToStart => _qEdit.killToStart(),
          EditingAction.deleteWordBackward => _qEdit.killWordBackward(),
          EditingAction.deleteWordForward => _qEdit.killWordForward(),
        };
        _renderQueueDisplay();
      case AltKey():
      case FunctionKey():
      case UnknownEscape():
        // Alt word-motion chords (Alt+b/d/f) and unknown sequences stay
        // unhandled; F-keys and wheel/scroll never drive the queue line.
        break;
    }
  }

  void _renderQueueDisplay() {
    final queueCount = _queueCountProvider?.call() ?? _qCount;
    if (_qEdit.buffer.isNotEmpty) {
      _renderDraft(_qEdit);
    } else if (queueCount > 0) {
      final useColor = screen.ansi.useColor;
      final label = useColor
          ? screen.colorize(screen.theme.lineEditor.dim, '[$queueCount queued]')
          : '[$queueCount queued]';
      screen.input.render(prompt: label, buffer: '', cursor: 0);
    } else {
      // An empty capture window (e.g. a slow /compact still summarizing) must
      // keep painting the prompt row: clearing here blanked the input line for
      // the whole dispatch — nothing else owned the row until readLine
      // re-armed — so the prompt visibly vanished mid-command (tin-y8kh).
      // Rendering an empty buffer keeps the cursor parked and the row alive.
      screen.input.render(prompt: _currentPrompt, buffer: '', cursor: 0);
    }
  }
}

final class _EditorInputSession implements InputSession {
  _EditorInputSession(
      {required this.globalKeys,
      required this.panelNavigation,
      required this.acceptPaste,
      required this.releaseOnEscape,
      required this.release,
      required this.onDispose});
  final bool globalKeys, panelNavigation;
  bool acceptPaste, releaseOnEscape;
  bool localEscape = false;
  @override
  void configure(
      {bool? acceptPaste, bool? releaseOnEscape, bool? localEscape}) {
    if (acceptPaste != null) this.acceptPaste = acceptPaste;
    if (localEscape != null) this.localEscape = localEscape;
    if (releaseOnEscape != null) this.releaseOnEscape = releaseOnEscape;
  }

  final void Function() release, onDispose;
  final _events = Queue<InputEvent>();
  final _reads = Queue<Completer<InputEvent>>();
  final heldPastes = <PasteInput>[];
  final _closed = Completer<void>();
  bool _disposed = false;
  bool _cancelled = false;
  @override
  bool get isClosed => _disposed;
  @override
  Future<void> get closed => _closed.future;
  @override
  Future<InputEvent> read() {
    if (_disposed || _cancelled)
      return Future.value(ControlKey(ControlCode.ctrlC));
    if (_events.isNotEmpty) return Future.value(_events.removeFirst());
    final next = Completer<InputEvent>();
    _reads.add(next);
    return next.future;
  }

  void add(InputEvent event) {
    if (_disposed || _cancelled) return;
    if (_reads.isNotEmpty) {
      _reads.removeFirst().complete(event);
    } else {
      _events.add(event);
    }
  }

  // Cancellation settles readers but leaves the queue attached until its
  // owner exits. Keys already in the backend batch cannot reach a later dialog.
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _events.clear();
    while (_reads.isNotEmpty) {
      _reads.removeFirst().complete(ControlKey(ControlCode.ctrlC));
    }
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancel();
    try {
      onDispose();
    } finally {
      _closed.complete();
    }
  }
}
