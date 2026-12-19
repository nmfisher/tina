/// TUI presentation for an external ACP agent: the existing chat/plans/
/// status views over [AcpClientConnection], plus an ACP-option permission
/// dialog that returns the exact `optionId` the agent offered.
library;

import 'dart:async';

import 'package:tina_console/tina_console.dart';
import 'package:tina_host/tina_host.dart'
    show SessionAttachment, SessionSnapshot;
import 'package:tina_tui/tina_tui.dart'
    show SessionPresentation, SessionSettingsView;

import '../console_catalog.dart' show connectionViewFor;
import 'acp_client_connection.dart';

final class AcpPluginViews {
  AcpPluginViews(this._connection) {
    _attachment = _connection.attach();
    unawaited(_observe());
  }

  final AcpClientConnection _connection;
  late final SessionAttachment _attachment;
  final _listeners = <Object, void Function(String, ConsoleContribution)>{};
  final _unlisteners = <Object, void Function(String)>{};
  final _replayed = <Object, Set<String>>{};
  List<String> _plugins = const [];
  bool _disposed = false;

  Map<String, ConsoleContribution> current() => _views(_plugins);

  Map<String, ConsoleContribution> _views(List<String> plugins) {
    final result = <String, ConsoleContribution>{};
    final ids = <String>{
      ...plugins,
      'tina/status-strip-tui',
      'tina/approvals-stream',
    };
    for (final id in ids) {
      final view = id == 'tina/approvals-stream'
          ? AcpPermissionView(_connection.permissions)
          : connectionViewFor(id, _connection);
      if (view != null) result[id] = view;
    }
    return result;
  }

  void Function() listen(
    void Function(String, ConsoleContribution) loaded,
    void Function(String) unloading,
  ) {
    final key = Object();
    _listeners[key] = loaded;
    _unlisteners[key] = unloading;
    // SessionView calls createViews immediately after listenViews. Record
    // those view ids so the snapshot observer does not attach a second copy.
    _replayed[key] = _views(_plugins).keys.toSet();
    return () {
      _listeners.remove(key);
      _unlisteners.remove(key);
      _replayed.remove(key);
    };
  }

  Future<void> _observe() async {
    var snapshot = _attachment.initial;
    while (!_disposed) {
      _apply(snapshot);
      final update = await _attachment.next();
      if (update == null || _disposed) return;
      snapshot = update.snapshot;
    }
  }

  void _apply(SessionSnapshot snapshot) {
    final plugins = snapshot.plugins;
    if (plugins.length == _plugins.length && plugins.every(_plugins.contains)) {
      return;
    }
    _plugins = plugins;
    for (final key in _listeners.keys.toList()) {
      final replayed = _replayed[key];
      if (replayed == null) continue;
      for (final id in replayed.where((id) => !plugins.contains(id)).toList()) {
        replayed.remove(id);
        try {
          _unlisteners[key]?.call(id);
        } catch (_) {
          /* A stale view must not block the next update. */
        }
      }
      for (final id in plugins.where((id) => !replayed.contains(id)).toList()) {
        final view = connectionViewFor(id, _connection);
        if (view == null) continue;
        replayed.add(id);
        try {
          _listeners[key]!(id, view);
        } catch (_) {
          replayed.remove(id);
        }
      }
    }
  }
}

SessionPresentation presentationForAcpClient(AcpClientConnection connection) {
  final views = AcpPluginViews(connection);
  return SessionPresentation(
    theme: () => const Theme.defaults(),
    configNote: 'Connected to external ACP agent ${connection.agentName}',
    quitRequested: () => false,
    createViews: views.current,
    listenViews: views.listen,
    listenTheme: (listener) => () {},
    settingsFor: (context) => SessionSettingsView(
      open: (_) async =>
          'This session is owned by an external ACP agent. Use the agent\'s '
          'own configuration or its advertised config options.',
      repaint: () {},
      close: () {},
    ),
  );
}

/// The ACP permission dialog. Unlike Tina's approval dialog, the agent
/// chooses the option list; the dialog returns the selected `optionId`.
final class AcpPermissionView
    implements ConsoleContribution, ConsoleApprovalStatus {
  AcpPermissionView(this.permissions);
  final AcpPermissionClient permissions;

  ConsoleContext? _context;
  void Function()? _unlisten;
  final _pending = <String, _PermissionDraft>{};

  @override
  bool get awaitingApproval => permissions.pending.isNotEmpty;

  @override
  void attachConsole(ConsoleContext context) {
    if (_context != null) throw StateError('permission view already attached');
    _context = context;
    _unlisten = permissions.listen((requests) {
      final ids = requests.map((r) => r.id).toSet();
      for (final entry in _pending.entries.toList()) {
        if (!ids.contains(entry.key)) {
          entry.value.close();
          _pending.remove(entry.key);
        }
      }
      for (final request in requests) {
        if (_pending.containsKey(request.id)) continue;
        final draft = _PermissionDraft(request);
        _pending[request.id] = draft;
        unawaited(_present(context, draft));
      }
    });
  }

  bool _active(_PermissionDraft draft) =>
      !draft.closed.isCompleted &&
      permissions.pending.any((request) => request.id == draft.request.id);

  Future<void> _present(ConsoleContext context, _PermissionDraft draft) async {
    try {
      await context.interactIf(() => _active(draft), () async {
        final input = context.openInputSession(
          globalKeys: true,
          panelNavigation: false,
          acceptPaste: false,
          releaseOnEscape: true,
          cancelSignal: draft.closed.future,
        );
        final overlay = OverlayRegion(context.screen, Rect.empty);
        final cursor = context.screen.claimCursor();
        var disposed = false;
        void dispose() {
          if (disposed) return;
          disposed = true;
          input.dispose();
          cursor.release();
          overlay.dispose();
        }

        draft.dispose = dispose;
        var selected = 0, top = 0, page = 1;
        final request = draft.request;
        void answer(String? optionId) {
          if (optionId == null) {
            permissions.cancel(request.id);
          } else {
            permissions.respond(request.id, optionId);
          }
        }

        void paint() {
          final screen = context.screen;
          final bounds = dialogBounds(
            screen.layout,
            preferredWidth: 78,
            preferredHeight: 16,
          );
          final framed = bounds.width >= 4 && bounds.height >= 6;
          final width = (bounds.width - (framed ? 4 : 0)).clamp(0, 78);
          final body = StringBuffer(request.title);
          if (request.description case final description?
              when description.isNotEmpty) {
            body.write('\n$description');
          }
          if (request.toolTitle.isNotEmpty &&
              request.toolTitle != request.title) {
            body.write('\n\n${request.toolTitle}');
          }
          body.write('\n');
          for (var i = 0; i < request.options.length; i++) {
            final option = request.options[i];
            body.write(
              '\n${i == selected ? '›' : ' '} ${i + 1}. '
              '${option.name} (${option.kind})',
            );
          }
          final rows = [
            for (final line in body.toString().split('\n'))
              ...wrapDialogWords(_plainDialog(line), width),
          ];
          page = (bounds.height - (framed ? 5 : 1)).clamp(1, 12);
          top = top.clamp(0, (rows.length - page).clamp(0, rows.length));
          final prompt = rows.skip(top).take(page).toList();
          final footer = rows.length > page
              ? 'PgUp/PgDn scroll · ↑/↓ select · Enter choose · Esc cancel'
              : '↑/↓ select · Enter choose · Esc cancel';
          final lines = framed
              ? dialogBoxLines(
                  width: bounds.width,
                  height: bounds.height,
                  title: 'Permission request',
                  body: prompt,
                  footer: footer,
                  paint: (text) =>
                      screen.colorize(screen.theme.border.focus, text),
                )
              : [...prompt, footer].take(bounds.height).toList();
          screen.frame(() {
            overlay.update(bounds: bounds, lines: lines);
            if (bounds.height > 0 && width > 0) {
              cursor.place(
                bounds.row + (framed ? 1 : 0) + prompt.length,
                bounds.col + (framed ? 2 : 0),
              );
            }
          });
        }

        try {
          context.requestAttention();
          while (_active(draft)) {
            paint();
            final event = await input.read();
            if (!_active(draft)) break;
            switch (event) {
              case ArrowKey(direction: ArrowDirection.pageUp):
                top -= page;
              case ArrowKey(direction: ArrowDirection.pageDown):
                top += page;
              case ArrowKey(direction: ArrowDirection.down):
                selected = (selected + 1) % request.options.length;
              case ArrowKey(direction: ArrowDirection.up):
                selected =
                    (selected - 1 + request.options.length) %
                    request.options.length;
              case ControlKey(code: ControlCode.enter):
                answer(request.options[selected].optionId);
                return;
              case EscapeKey():
                answer(null);
                return;
              case ControlKey(code: ControlCode.ctrlC):
                return;
              case CharInput(:final text):
                final number = int.tryParse(text);
                if (number != null &&
                    number >= 1 &&
                    number <= request.options.length) {
                  answer(request.options[number - 1].optionId);
                  return;
                }
              default:
                break;
            }
          }
        } finally {
          dispose();
          draft.dispose = null;
        }
      });
    } catch (_) {
      // A presenter failure must not fabricate a decision.
    } finally {
      if (identical(_pending[draft.request.id], draft)) {
        _pending.remove(draft.request.id);
      }
    }
  }

  @override
  void repaintConsole() {}

  @override
  void detachConsole() {
    _unlisten?.call();
    _unlisten = null;
    _context = null;
    for (final draft in _pending.values) {
      draft.close();
    }
    _pending.clear();
  }
}

final class _PermissionDraft {
  _PermissionDraft(this.request);
  final AcpPermissionRequest request;
  final closed = Completer<void>();
  void Function()? dispose;
  void close() {
    if (!closed.isCompleted) closed.complete();
    dispose?.call();
  }
}

String _plainDialog(String value) =>
    value.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), ' ');
