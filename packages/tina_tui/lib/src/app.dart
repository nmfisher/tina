library;

import 'dart:async';

import 'package:tina_console/tina_console.dart';
import 'package:tina_console/notcurses.dart';
import 'package:tina_console/src/platform_env.dart';
import 'app_stdio.dart';

import 'settings_panel.dart';
import 'settings_management.dart';
import 'session_view.dart';
export 'theme.dart';
import 'session_selection.dart';
import 'terminal_startup.dart';
import 'yes_no_prompt.dart';

/// Render [view] until the user quits or stdin ends, then detach it.
/// The application supplies session creation and ownership callbacks. Without
/// them, closing the terminal leaves the observed session running.
///
/// The named seams exist for tests: [screen] replaces the real
/// full-screen one, [editorFor] replaces the raw-mode line editor and
/// [consoleContextFor] supplies frontend capabilities to UI contributions. Returns 0 — the
/// process exits nonzero only on a startup failure, before this runs.
Future<int> runApp(
  SessionView view, {
  ConsoleWorkspace? workspace,
  Future<ConsoleSessionView> Function(String? model)? createSession,
  ConsoleViewClosed? onViewClosed,
  Future<void> Function()? onExit,
  Screen? screen,
  LineEditor Function(Screen screen)? editorFor,
  ConsoleContext Function(Screen, LineEditor)? consoleContextFor,
  Stream<ScreenLayout>? resizes,
  String backend = 'auto',
  StartupTerminal? startup,
  Map<String, String>? environment,
}) async {
  final submissions = <Future<void>>{};
  final done = Completer<void>();
  var stopping = false;
  void Function()? releaseQueueStatus, releaseBackendStatus, releaseActivity;
  StreamSubscription<ScreenLayout>? resizeSubscription;
  StreamSubscription<ProcessSignal>? interruptSubscription;
  Screen? terminalScreen;
  LineEditor? terminalEditor;
  var ownsTty = false;
  bool? previousEchoMode, previousLineMode;
  void Function()? restoreFlowControl;
  try {
    if (workspace != null && createSession == null) {
      throw ArgumentError('A workspace requires a session factory');
    }
    final selection =
        resolveBackendSelection(backend, environment: environment);
    final s = terminalScreen = startup?.screen ??
        screen ??
        _newScreen(theme: view.theme, backend: selection.backend);
    if (startup != null) s.setTheme(view.theme);
    final tmuxNotice = startup?.tmuxNotice ?? selection.tmuxNotice;
    final editor = terminalEditor = startup?.editor ??
        (editorFor != null
            ? editorFor(s)
            : LineEditor(
                screen: s,
                input: s.backend is NotcursesBackend
                    ? (s.backend as NotcursesBackend).createInputBackend()
                    : null));
    editor.restoreHistory(view.inputHistory);
    final console = consoleContextFor?.call(s, editor) ??
        ConsoleContext(screen: s, editor: editor);
    // Completion sources are view state, not backend wiring: a custom
    // editor (the wasm TUI's ANSI-over-WASI one, built with its own
    // input backend) gets the same '/' command picker and '@' file
    // picker as the built-in editor, unless its factory wired its own
    // providers. The editorFor guard left the wasm TUI with no
    // completion surface at all — '/' popped nothing (commit 27).
    if (editor.commandProvider == null) {
      editor.commandProvider = view.commandCompletion;
    }
    if (editor.completionProvider == null) {
      editor.completionProvider = view.fileCompletion;
    }
    if (editor.bangCompletion == null) {
      editor.bangCompletion = view.bangCompletion;
    }
    ownsTty = startup == null &&
        screen == null &&
        s.io.hasTerminal &&
        s.backend is! NotcursesBackend;
    if (ownsTty) {
      try {
        previousEchoMode = s.io.echoMode;
        previousLineMode = s.io.lineMode;
        s.io.setEchoMode(false);
        s.io.setLineMode(false);
        restoreFlowControl = TerminalStartupSnapshot.suspendFlowControl();
      } catch (_) {}
    }
    if (!s.passthrough) s.enterAltScreen();
    releaseBackendStatus = console.bindStatus(
        () => [
              RenderLine(runs: [
                RenderRun(s.backend is NotcursesBackend ? 'notcurses' : 'ansi',
                    s.theme.chat.dim),
                if (tmuxNotice != null)
                  RenderRun('  ·  $tmuxNotice', s.theme.chat.dim),
              ])
            ],
        priority: -20);
    if (s.backend is NotcursesBackend) await editor.input.ready;
    interruptSubscription = s.io
        .watchSignal(ProcessSignal.sigint)
        .listen((_) => editor.inject(ControlKey(ControlCode.ctrlC)));
    resizeSubscription = (resizes ??
            (screen == null
                ? s.io.watchSignal(ProcessSignal.sigwinch).map((_) =>
                    ScreenLayout.fromSize(
                        s.io.terminalColumns, s.io.terminalLines,
                        split: false))
                : const Stream<ScreenLayout>.empty()))
        .listen((layout) {
      s.resize(layout);
      if (workspace != null)
        workspace.repaintConsole();
      else {
        editor.handleResize();
        view.repaintConsole();
      }
    });
    if (workspace != null) {
      return await workspace.runConsole(console, view, createSession!,
          onViewClosed: onViewClosed);
    }
    view.attachConsole(console);
    releaseQueueStatus = console.bindStatus(() {
      final count = view.pendingInputCount;
      return count == 0
          ? []
          : [
              RenderLine(align: StatusAlign.right, runs: [
                RenderRun(
                    '$count ${count == 1 ? 'message' : 'messages'} queued',
                    s.theme.chat.yellow)
              ])
            ];
    }, priority: 0);
    s.frame(() {
      s.redrawFrame();
      view.repaintConsole();
      s.input.render(
          prompt: editor.promptBuilder?.call() ?? '› ', buffer: '', cursor: 0);
    });
    editor.onCancelRequest = editor.onDoubleEscape = () {
      if (!view.canCancel) return false;
      view.cancel();
      return true;
    };
    releaseActivity = view.listenActivity(() {
      console.refreshStatus();
      if ((view.quitRequested || view.status.closed || view.status.stopping) &&
          !done.isCompleted) done.complete();
    });
    // One editor remains armed while work starts, ends or transfers between
    // clients. Submission futures track teardown only; shared status owns busy.
    await Future.any([
      editor.readLines('› ', onLine: (line) {
        if (stopping || done.isCompleted || line.isEmpty) return;
        late final Future<void> work;
        work = view.submit(line).catchError((Object error) {
          if (!stopping) view.notice('Command error: $error');
        }).whenComplete(() => submissions.remove(work));
        submissions.add(work);
      }),
      done.future,
    ]);
    return 0;
  } finally {
    stopping = true;
    final s = terminalScreen;
    final editor = terminalEditor;
    // Detach first, including local dialogs. The owner separately drains all
    // runtime work, including submissions made through another connection.
    releaseQueueStatus?.call();
    releaseBackendStatus?.call();
    releaseActivity?.call();
    view.close();
    editor?.onCancelRequest = null;
    editor?.onDoubleEscape = null;
    try {
      // An owning application settles the session before releasing resources.
      // A borrowed view must not wait for work that continues after detach;
      // its submitted futures already have error handlers attached.
      if (onExit != null) {
        await Future.wait([
          Future.sync(onExit),
          ...submissions,
        ]);
      }
    } finally {
      await interruptSubscription?.cancel();
      await resizeSubscription?.cancel();
      if (ownsTty) {
        restoreFlowControl?.call();
        try {
          if (s != null && previousEchoMode != null) {
            s.io.setEchoMode(previousEchoMode);
          }
          if (s != null && previousLineMode != null) {
            s.io.setLineMode(previousLineMode);
          }
        } catch (_) {}
      }
      if (startup != null)
        startup.close();
      else {
        editor?.close(reportLatency: false);
        s?.dispose();
        if (s != null && !s.passthrough) s.leaveAltScreen();
      }
      editor?.reportInputLatency();
    }
  }
}

/// The resolved `--backend` selection: the renderer to construct and, when
/// tmux demoted `auto` to ANSI, the one-line notice the status bar shows.
///
/// Inside tmux (`$TMUX` set) `auto` selects ANSI: notcurses renders
/// unpredictably there — its glyph layout disagrees with tmux's raster
/// (tin-q4vz, tin-p8k2), its DA1 reply confuses the vendored input automaton,
/// and a detached session needs the reply-guard detour that surrenders
/// colour detection (tin-r2vd). An explicit `--backend` always wins and
/// silences the notice; outside tmux nothing changes.
({String backend, String? tmuxNotice}) resolveBackendSelection(String backend,
    {Map<String, String>? environment}) {
  if (backend != 'auto') return (backend: backend, tmuxNotice: null);
  final insideTmux =
      ((environment != null ? environment['TMUX'] : platformEnv('TMUX')) ?? '')
          .isNotEmpty;
  if (!insideTmux) return (backend: backend, tmuxNotice: null);
  return (
    backend: 'ansi',
    tmuxNotice: 'tmux: --backend ansi renders more predictably than notcurses',
  );
}

/// The real screen: size off the process's stdout, selected backend, no
/// menu bar — one chat panel, one status row, one input row. Without a
/// terminal there is no size to ask for (`terminalColumns` throws on a
/// pipe), so debug and CI runs fall back to a conventional 80×24. The
/// caller resolves the selection first ([resolveBackendSelection]); this
/// constructor only honours the name it is given.
Screen _newScreen({Theme? theme, required String backend}) {
  const appIo = AppStdio();
  var columns = 80;
  var lines = 24;
  if (appIo.hasTerminal) {
    columns = appIo.terminalColumns;
    lines = appIo.terminalLines;
  }
  final layout = ScreenLayout.fromSize(columns, lines, split: false);
  final interactive = appIo.hasTerminal && appIo.stdinHasTerminal;
  if (backend == 'notcurses' && !interactive) {
    throw StateError('--backend notcurses requires a terminal');
  }
  if (backend != 'ansi' && interactive) {
    TerminalStartupSnapshot? snapshot;
    NotcursesBackend? native;
    try {
      snapshot = TerminalStartupSnapshot.capture();
      native = NotcursesBackend.create(io: const AppStdio());
      return Screen.withBackend(
          backend: native,
          io: const AppStdio(),
          theme: theme ?? const Theme.defaults(),
          layout: layout);
    } catch (_) {
      try {
        native?.enterAltScreen();
        native?.leaveAltScreen();
      } finally {
        snapshot?.restore();
      }
      if (backend == 'notcurses') rethrow;
    } finally {
      snapshot?.dispose();
    }
  }
  return Screen(
    io: const AppStdio(),
    theme: theme ?? const Theme.defaults(),
    layout: layout,
  );
}

/// What a pre-app question needs from the startup terminal: ask, and
/// release when the caller opened it only for that question. The CLI's
/// gitignore offer is typed against this so its decision logic can be
/// scripted without a screen.
abstract interface class AskTerminal {
  Future<bool?> askYesNo({
    required String title,
    required String message,
    bool defaultYes,
  });
  void close();
}

/// One terminal owner from the startup picker through the resumed app. The
/// same reader stays attached to stdin; native terminal initialization runs
/// once. The CLI also closes this on cancellation or assembly failure.
final class StartupTerminal implements AskTerminal {
  StartupTerminal._(this.screen, this.editor, this._echo, this._line,
      {String? tmuxNotice})
      : _tmuxNotice = tmuxNotice;
  final Screen screen;
  final LineEditor editor;

  /// Non-null when startup resolved `auto` inside tmux and demoted it to
  /// ANSI; runApp binds it into the status bar. Never set for an explicit
  /// `--backend` or a shell outside tmux.
  final String? _tmuxNotice;

  /// The fallback notice this terminal was opened with, if any.
  String? get tmuxNotice => _tmuxNotice;
  final bool? _echo;
  final bool? _line;
  void Function()? _restoreFlowControl;
  bool _closed = false;

  factory StartupTerminal.open(
      {String backend = 'auto', Map<String, String>? environment}) {
    final selection =
        resolveBackendSelection(backend, environment: environment);
    final screen = _newScreen(backend: selection.backend);
    final native = screen.backend is NotcursesBackend;
    final editor = LineEditor(
        screen: screen,
        input: native
            ? (screen.backend as NotcursesBackend).createInputBackend()
            : null);
    final terminal = StartupTerminal._(screen, editor,
        native ? null : screen.io.echoMode,
        native ? null : screen.io.lineMode,
        tmuxNotice: selection.tmuxNotice);
    try {
      if (!native) {
        screen.io.setEchoMode(false);
        screen.io.setLineMode(false);
        terminal._restoreFlowControl = TerminalStartupSnapshot.suspendFlowControl();
      }
      screen.enterAltScreen();
      return terminal;
    } catch (_) {
      terminal.close();
      rethrow;
    }
  }

  Future<String?> pickSession(List<SessionChoice> sessions) async {
    await editor.input.ready;
    final picker = SessionPicker(screen, editor, sessions);
    final resize = screen.io.watchSignal(ProcessSignal.sigwinch).listen((_) {
      screen.resize(ScreenLayout.fromSize(
          screen.io.terminalColumns, screen.io.terminalLines,
          split: false));
      picker.repaint();
    });
    try {
      return await picker.run();
    } finally {
      await resize.cancel();
    }
  }

  /// Ask one yes/no question on this terminal before the app starts.
  /// Null when dismissed — the caller treats that as "not now", never yes.
  Future<bool?> askYesNo({
    required String title,
    required String message,
    bool defaultYes = true,
  }) async {
    await editor.input.ready;
    final prompt = YesNoPrompt(screen, editor,
        title: title, message: message, defaultYes: defaultYes);
    final resize = screen.io.watchSignal(ProcessSignal.sigwinch).listen((_) {
      screen.resize(ScreenLayout.fromSize(
          screen.io.terminalColumns, screen.io.terminalLines,
          split: false));
      prompt.repaint();
    });
    try {
      return await prompt.run();
    } finally {
      await resize.cancel();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    // Restoring modes precedes closing stdin; Dart can release its descriptor.
    _restoreFlowControl?.call();
    if (_echo != null) screen.io.setEchoMode(_echo);
    if (_line != null) screen.io.setLineMode(_line);
    editor.close(reportLatency: false);
    screen.dispose();
    screen.leaveAltScreen();
  }
}

/// A standalone settings screen using application-supplied operations.
/// The application owns the configuration lifetime; the panel closes its client.
Future<bool> runSettingsEditor(SettingsManagement management,
    {String backend = 'auto', StartupTerminal? startup}) async {
  final terminal = startup ?? StartupTerminal.open(backend: backend);
  final screen = terminal.screen;
  final editor = terminal.editor;
  final panel = SettingsPanel(screen, editor, configure: true);
  StreamSubscription<ProcessSignal>? resize;
  try {
    await editor.input.ready;
    resize = screen.io.watchSignal(ProcessSignal.sigwinch).listen((_) {
      screen.resize(ScreenLayout.fromSize(
          screen.io.terminalColumns, screen.io.terminalLines,
          split: false));
      panel.repaint();
    });
    return await panel.run(management: management);
  } finally {
    await resize?.cancel();
    terminal.close();
  }
}
