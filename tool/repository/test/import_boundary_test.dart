import 'dart:convert';
import 'dart:io';
import 'package:tina_repository_tools/repository.dart';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:tina_repository_tools/src/architecture/policy.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';

Future<void> main() async {
  final repository = (await repositoryRoot()).uri;
  test(
    'owned sources and manifests obey architecture policy and exact baseline',
    () async {
      final root = repository.toFilePath();
      final policy = ArchitecturePolicy.read(
        p.join(root, 'tool/repository/policy.json'),
      );
      final result = checkWorkspace(root, policy);
      final baseline =
          jsonDecode(
                File(
                  p.join(
                    root,
                    'tool/repository',
                    policy.data['baseline'] as String,
                  ),
                ).readAsStringSync(),
              )
              as List;
      expect(applyBaseline(result.violations, baseline), isEmpty);
      expect(result.files, greaterThan(0));
    },
  );
  final configFile = repository.resolve(
    'apps/tina_cli/.dart_tool/package_config.json',
  );
  final config = jsonDecode(File.fromUri(configFile).readAsStringSync()) as Map;
  final packages = <String, Uri>{
    for (final entry in config['packages'] as List)
      entry['name'] as String: Directory.fromUri(
        configFile.resolve(entry['rootUri'] as String),
      ).uri.resolve(entry['packageUri'] as String? ?? ''),
  };

  List<String> violations(String start, Set<String> forbidden) {
    final seen = <Uri>{};
    final failures = <String>[];
    void visit(Uri uri, List<String> chain) {
      if (!seen.add(uri)) return;
      final relative = p.relative(
        File.fromUri(uri).path,
        from: repository.toFilePath(),
      );
      if (forbidden.contains(relative)) {
        failures.add([...chain, relative].join(' -> '));
        return;
      }
      final unit = parseString(
        content: File.fromUri(uri).readAsStringSync(),
        path: uri.toFilePath(),
        throwIfDiagnostics: false,
      ).unit;
      for (final directive in unit.directives) {
        if (directive is! UriBasedDirective) continue;
        final targets = <String?>[directive.uri.stringValue];
        if (directive is NamespaceDirective) {
          targets.addAll(
            directive.configurations.map((c) => c.uri.stringValue),
          );
        }
        for (final target in targets.whereType<String>()) {
          final next = Uri.parse(target);
          if (next.scheme == 'dart') {
            if (forbidden.contains(target))
              failures.add([...chain, relative, target].join(' -> '));
            continue;
          }
          if (next.scheme == 'package') {
            final name = next.pathSegments.first;
            if (forbidden.contains(name)) {
              failures.add([...chain, relative, target].join(' -> '));
              continue;
            }
            final root = packages[name];
            if (root == null) throw StateError('Unresolved package $name');
            visit(root.resolve(next.pathSegments.skip(1).join('/')), [
              ...chain,
              relative,
            ]);
          } else {
            visit(uri.resolveUri(next), [...chain, relative]);
          }
        }
      }
    }

    visit(repository.resolve(start), []);
    return failures;
  }

  test(
    'CLI executable cannot reach legacy app, workflow or repository indexing',
    () {
      expect(
        violations('apps/tina_cli/bin/tina.dart', {
          'tina_app',
          'tina_engine',
          'attractor',
          'packages/classification/lib/exploration.dart',
          'packages/classification/lib/src/exploration/exploration_workflow.dart',
          'tina_index',
          'tina_workflows',
        }),
        isEmpty,
      );
      expect(
        File.fromUri(repository.resolve('pubspec.yaml')).existsSync(),
        isFalse,
      );
    },
  );
  test('configuration reader has no transitive terminal dependency', () {
    expect(
      violations('apps/tina_cli/lib/src/config_document.dart', {
        'tina_console',
        'dart_notcurses',
      }),
      isEmpty,
    );
  });
  test(
    'chat rendering and connection adapter cannot reach the runtime chat plugin',
    () {
      for (final source in [
        'packages/plugins/tina_chat_tui/lib/src/chat_tui.dart',
        'packages/plugins/tina_chat_tui/lib/src/connection_chat.dart',
      ]) {
        expect(
          violations(source, {
            'packages/plugins/tina_chat/lib/tina_chat.dart',
            'apps/tina_cli/lib/src/assembly.dart',
          }),
          isEmpty,
        );
      }
    },
  );
  test('activity browser cannot reach runtime activity, chat or assembly', () {
    expect(
      violations(
        'packages/plugins/tina_activity_tui/lib/tina_activity_tui.dart',
        {
          'packages/plugins/tina_activity/lib/tina_activity.dart',
          'packages/plugins/tina_chat/lib/tina_chat.dart',
          'apps/tina_cli/lib/src/assembly.dart',
        },
      ),
      isEmpty,
    );
  });
  test('read-only inspectors cannot reach plugin implementations or files', () {
    for (final source in [
      'packages/plugins/tina_plans_tui/lib/tina_plans_tui.dart',
      'packages/plugins/tina_classification_tui/lib/tina_classification_tui.dart',
      'packages/plugins/tina_dynamic_context_tui/lib/tina_dynamic_context_tui.dart',
    ]) {
      expect(
        violations(source, {
          'packages/plugins/tina_plans/lib/src/plans.dart',
          'packages/classification/lib/plugin.dart',
          'packages/classification/lib/typesafe_classifier.dart',
          'packages/classification/lib/src/input/category_learner.dart',
          'packages/plugins/tina_dynamic_context/lib/src/context_plugin.dart',
          'packages/plugins/tina_dynamic_context/lib/src/context_file_mirror.dart',
          'apps/tina_cli/lib/src/assembly.dart',
        }),
        isEmpty,
        reason: source,
      );
    }
  });
  test('session composition has no transitive frontend dependency', () {
    expect(
      violations('apps/tina_cli/lib/session.dart', {
        'tina_tui',
        'tina_console',
        'dart_notcurses',
        'tina_chat_tui',
        'tina_activity_tui',
        'tina_dynamic_context_tui',
        'tina_cwd_tui',
        'tina_approvals_tui',
        'tina_plans_tui',
        'tina_classification_tui',
        'tina_mcp_tui',
      }),
      isEmpty,
    );
  });
  test('model and mode views cannot reach runtime controls or providers', () {
    for (final source in [
      'packages/plugins/tina_chat_tui/lib/src/session_controls.dart',
      'packages/plugins/tina_chat_tui/lib/src/mode_tui.dart',
      'packages/plugins/tina_chat_tui/lib/src/connection_controls.dart',
    ]) {
      expect(
        violations(source, {
          'packages/plugins/tina_mode/lib/tina_mode.dart',
          'packages/plugins/tina_mode/lib/operations.dart',
          'packages/plugins/tina_session_controls/lib/tina_session_controls.dart',
          'packages/plugins/tina_session_controls/lib/operations.dart',
          'tina_providers',
          'tina_llm',
          'apps/tina_cli/lib/src/assembly.dart',
        }),
        isEmpty,
        reason: source,
      );
    }
  });
  test('reusable TUI cannot reach application or concrete feature owners', () {
    expect(
      violations('packages/tina_tui/lib/tina_tui.dart', {
        'tina',
        'tina_tools',
        'tina_llm',
        'tina_persistence',
        'tina_chat',
        'tina_plans',
        'tina_approvals',
        'tina_mcp',
      }),
      isEmpty,
    );
  });
  test('process launcher fixture keeps the TUI out of child startup', () {
    expect(
      violations('apps/tina_cli/test/fixtures/process_launcher.dart', {
        'tina_tui',
        'tina_console',
        'dart_notcurses',
      }),
      isEmpty,
      reason: 'Each spawned JIT command must avoid compiling the full TUI.',
    );
  });
  test('runtime feature construction cannot import a presentation package', () {
    expect(
      violations('apps/tina_cli/lib/src/plugin_catalog.dart', {
        'tina_console',
        'dart_notcurses',
        'tina_chat_tui',
        'tina_activity_tui',
        'tina_dynamic_context_tui',
        'tina_cwd_tui',
        'tina_approvals_tui',
        'tina_plans_tui',
        'tina_classification_tui',
        'tina_mcp_tui',
      }),
      isEmpty,
    );
  });
  test(
    'session view cannot reach application assembly or concrete runtime services',
    () {
      expect(
        violations('packages/tina_tui/lib/src/session_view.dart', {
          'apps/tina_cli/lib/src/assembly.dart',
          'apps/tina_cli/lib/src/tui_session.dart',
          'apps/tina_cli/lib/src/tui_presentation.dart',
          'packages/tina_tui/lib/src/settings_panel.dart',
          'tina_tools',
          'tina_persistence',
          'tina_llm',
        }),
        isEmpty,
      );
    },
  );
  test(
    'settings dialogs cannot reach configuration owners or runtime services',
    () {
      for (final entry in ['settings_panel.dart', 'providers_panel.dart']) {
        expect(
          violations('packages/tina_tui/lib/src/$entry', {
            'apps/tina_cli/lib/src/assembly.dart',
            'apps/tina_cli/lib/src/assembly_config.dart',
            'apps/tina_cli/lib/src/config_document.dart',
            'apps/tina_cli/lib/src/scoped_config.dart',
            'apps/tina_cli/lib/src/config_settings_management.dart',
            'apps/tina_cli/lib/src/plugin_settings.dart',
            'tina_host',
            'tina_tools',
            'tina_llm',
            'tina_persistence',
          }),
          isEmpty,
          reason: entry,
        );
      }
    },
  );

  // ---- the payload-cast guard (commit 28) --------------------------------
  //
  // Lives in THIS file (after the baseline check above) so the planted
  // violation can never race the workspace assertion in a parallel
  // file: within one file the test runner is sequential.

  test('the payload-cast rule catches a planted as-cast', () async {
    final root = (await repositoryRoot()).path;
    final policy = ArchitecturePolicy.read(
      '$root/tool/repository/policy.json',
    );

    // A deliberately planted violation in an owned package's lib/: the
    // exact shape of the live wasm bug.
    final planted = p.join(
      root,
      'tool/repository/lib/_planted_payload_cast.dart',
    );
    File(planted).writeAsStringSync(
      '// Deliberate guard probe: must be flagged as payload-cast.\n'
      'Object probe(Object plugin) => plugin as ToolsPlugin;\n',
    );
    addTearDown(() {
      if (File(planted).existsSync()) File(planted).deleteSync();
    });

    final result = checkWorkspace(root, policy);
    final hit = result.violations
        .where((v) => v.rule == 'payload-cast')
        .where((v) => v.from.endsWith('_planted_payload_cast.dart'))
        .toList();

    expect(hit, hasLength(1), reason: 'the planted cast must be caught');
    expect(hit.single.target, 'ToolsPlugin');
    expect(hit.single.line, 2);
  });

  test('test directories are exempt: the scanner ignores test paths', () async {
    final root = (await repositoryRoot()).path;
    final policy = ArchitecturePolicy.read(
      '$root/tool/repository/policy.json',
    );
    final planted = p.join(
      root,
      'tool/repository/test/_planted_payload_cast.dart',
    );
    File(planted).writeAsStringSync(
      '// Tests may hold stubs; this must NOT be flagged.\n'
      'Object probe(Object plugin) => plugin as ToolsPlugin;\n',
    );
    addTearDown(() {
      if (File(planted).existsSync()) File(planted).deleteSync();
    });

    final result = checkWorkspace(root, policy);
    expect(
      result.violations.where((v) => v.rule == 'payload-cast').where(
          (v) => v.from.endsWith('_planted_payload_cast.dart')),
      isEmpty,
      reason: 'a cast inside test/ is not a production payload cast',
    );
  });
}
