import 'package:tina_engine_2/tina_engine_2.dart' show Command;
import 'package:tina_host/tina_host.dart';
import 'session_context.dart';

/// Shared by the native and Wasm terminal applications. The headless Wasm
/// engine has no workspace and leaves these commands unregistered.
PluginDefinition<SessionPluginContext> panelsDefinition() =>
    PluginDefinition<SessionPluginContext>(
      'tina/panels-tui',
      (c) => PresentationPlugin(
        id: 'tina/panels-tui',
        source: null,
        commands: [
          Command(
            name: 'panels',
            description: 'switch, restore or minimize conversation panels',
            allowWhileRunning: true,
            handler: (_) =>
                c.terminal.writeln('Panels require the interactive console.'),
          ),
          Command(
            name: 'close',
            description: 'close the focused panel (Ctrl+X)',
            handler: (_) =>
                c.terminal.writeln('Panels require the interactive console.'),
          ),
        ],
      ),
      description:
          'Renders conversations in terminal panels with focus, minimize and '
          'close controls. Opening additional conversations from inside a '
          'running TUI was removed; start one by launching tina (or '
          '--resume/--continue).',
      live: false,
    );
