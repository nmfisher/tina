/// The wasm registry's wiring, as a VM test can see it.
///
/// `engine_registry.dart` reaches `dart:_wasm` through the component
/// runtime and the WASI store, so a test that imports it loads under
/// dart2wasm only — and no CI job runs dart2wasm tests (the `tina_wasm`
/// job excludes the `wasm-runtime` tag; nothing includes it). The old
/// `engine_registry_admin_test` lived in that gap and never ran
/// anywhere. What it pinned — the registry carries the admin plugin on
/// every session and the remote-prompt extension only when selected — is
/// checked here at the source level, which does run; the behaviour of
/// the admin plugin itself is `plugin_admin_loop_tools_test`, and the
/// composition as a whole is validated at every wasm boot (the assembly
/// refuses an enabled id the registry does not carry).
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_wasm/src/plugin_admin.dart';
import 'package:tina_wasm/src/remote_prompt_plugin.dart';

/// The definition lines of the registry, as source: each
/// `PluginDefinition<SessionPluginContext>(` call's id line.
String _definitions(String source) => source
    .split('\n')
    .where((l) =>
        l.contains('WasmPluginAdminPlugin.pluginId') ||
        l.contains('RemotePromptPlugin.pluginId') ||
        l.contains('if (includeRemotePromptPlugin)'))
    .join('\n');

void main() {
  final registry = File('lib/src/engine_registry.dart').readAsStringSync();

  test('the registry carries the admin on every session, ungated', () {
    expect(registry, contains('WasmPluginAdminPlugin.pluginId,'));
    final lines = _definitions(registry).split('\n');
    final remote = lines.indexWhere((l) => l.contains('if (includeRemotePromptPlugin)'));
    final remoteDef = lines.indexWhere((l) => l.contains('RemotePromptPlugin.pluginId'));
    final admin = lines.indexWhere((l) => l.contains('WasmPluginAdminPlugin.pluginId'));
    expect(remote, greaterThanOrEqualTo(0));
    expect(remoteDef, remote + 1, reason: 'the remote prompt sits under its gate');
    expect(admin, greaterThan(remoteDef), reason: 'the admin follows it');
    // Nothing between the remote-prompt definition and the admin is a
    // condition: the admin is mounted unconditionally.
    final between = lines.sublist(remoteDef + 1, admin);
    expect(between.where((l) => l.trimLeft().startsWith('if (')), isEmpty);
    expect(admin, lines.length - 1, reason: 'the admin is the last definition');
  });

  test('the remote-prompt extension is carried only when selected', () {
    expect(registry, contains('if (includeRemotePromptPlugin)'));
    expect(
        RegExp(r'if \(includeRemotePromptPlugin\)\s*PluginDefinition<SessionPluginContext>\(\s*RemotePromptPlugin\.pluginId,')
            .hasMatch(registry),
        isTrue);
    expect('RemotePromptPlugin.pluginId,'.allMatches(registry).length, 1,
        reason: 'named once, as a definition, under its gate');
  });

  test('both wasm roots mount the admin', () {
    for (final root in ['bin/engine.dart', 'bin/tui.dart']) {
      expect(File(root).readAsStringSync(), contains('WasmPluginAdminPlugin.pluginId,'),
          reason: '$root mounts the admin plugin (owner ruling, v0.10.12)');
    }
  });

  test('the ids the tests pinned', () {
    expect(WasmPluginAdminPlugin.pluginId, 'tina/wasm-plugin-admin');
    expect(RemotePromptPlugin.pluginId, startsWith('tina/'));
  });
}
