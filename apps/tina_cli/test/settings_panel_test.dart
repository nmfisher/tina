import 'package:tina/src/config_settings_management.dart';
import 'dart:io';
import 'dart:async';
import 'package:test/test.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina_console/testing.dart';
import 'package:tina_llm/tina_llm.dart';
import 'package:tina_settings/tina_settings.dart' show SettingScope;
import 'package:tina_providers/tina_providers.dart'
    show classifierTimeoutSetting, profileApproverModelSetting;
import 'package:tina_tui/tina_tui.dart';
import 'package:tina/session.dart';
import 'app_test.dart' show FakeIo, fakeScreen;
import 'package:tina/src/plugin_catalog.dart' show pluginDescriptions;

const descriptors = [
  ProviderDescriptor(
      id: 'custom',
      name: 'Custom',
      wire: ProviderWire.openAiCompatible,
      baseUrl: 'https://custom.example',
      keyEnvVar: 'CUSTOM_API_KEY',
      keyStyle: ProviderKeyStyle.bearer)
];

/// The app wiring under test: a model-ref setting (the approver leg)
/// edits through the contributed model picker.
final _approverModelEditor =
    [ModelSettingEditor([profileApproverModelSetting])];

void main() {
  late Directory directory;
  late File config;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('tina-settings-');
    config = File('${directory.path}/config')..writeAsStringSync('''
[default]
provider = "custom"
model = "original"
[providers.custom]
api_key = "original-secret"
models = ["original|Original", "next|Next", "hidden|Hidden"]
disabled_models = ["hidden"]
[plugins]
enabled = ["tina/chat-tui", "tina/session-controls"]
''');
  });
  tearDown(() => directory.deleteSync(recursive: true));
  final enter = ControlKey(ControlCode.enter);
  final down = ArrowKey(ArrowDirection.down);
  final escape = EscapeKey();
  final tab = ControlKey(ControlCode.tab);
  final save = ControlKey(ControlCode.ctrlS);

  Future<(bool, String)> drive(List<InputEvent> keys,
      {List<ProviderDescriptor> providerDescriptors = descriptors,
      void Function()? applyConfiguration,
      String initialQuery = '',
      bool temporary = false,
      bool configure = false,
      int width = 106,
      int height = 28,
      void Function(int index, String frame)? inspect,
      List<ScopedSettingEditor>? editors,
      void Function(SessionAssembly assembly)? verify}) async {
    final io = FakeIo();
    final screen = fakeScreen(io);
    screen.resize(ScreenLayout.fromSize(40, 8, split: false));
    final editor = LineEditor(screen: screen);
    var index = 0;
    late final SettingsPanel panel;
    panel = SettingsPanel(screen, editor,
        temporary: temporary, configure: configure,
        editors: editors ?? _approverModelEditor,
        readEvent: () async {
      if (index >= keys.length)
        fail('settings consumed more keys than expected');
      // Reflow every other key to exercise selection and edit preservation.
      screen.resize(ScreenLayout.fromSize(
          index.isEven ? 40 : 80, index.isEven ? 8 : 10,
          split: false));
      panel.repaint();
      if (inspect != null) {
        io.written.clear();
        screen.resize(ScreenLayout.fromSize(width, height, split: false));
        panel.repaint();
        final vt = VirtualTerminal(width: width, height: height)
          ..feed(io.written.toString());
        inspect(index, List.generate(vt.height, vt.rowText).join('\n'));
      }
      return keys[index++];
    });
    try {
      final assembly = SessionAssembly.start(
          descriptors: providerDescriptors,
          options: AssemblyOptions(configPath: config.path));
      try {
        final saved = await panel.run(
            initialQuery: initialQuery,
            management: ConfigSettingsManagement(
                applyConfiguration: applyConfiguration,
                descriptors: providerDescriptors,
                scopedSettings: assembly.settings,
                backend: assembly.settingsBackend,
                pluginSettings: assembly.pluginSettings,
                pluginManager: assembly.pluginManager,
                validatePlugins: assembly.validatePlugins,
                pluginDescriptions:
                    pluginDescriptions(assembly.pluginSettings.registry)));
        expect(index, keys.length);
        verify?.call(assembly);
        return (saved, io.written.toString());
      } finally {
        assembly.close();
      }
    } finally {
      editor.close();
      screen.dispose();
      io.closeInput();
    }
  }

  test('plugin search and help return to the original result', () async {
    final before = config.readAsStringSync();
    final (saved, _) = await drive([
      CharInput('tina/chat-tui'), enter, CharInput('zzz-no-match'),
      escape, CharInput('?'), ArrowKey(ArrowDirection.pageDown), escape,
      escape, escape, escape,
    ], inspect: (i, frame) {
      if (i == 1 || i == 8) {
        expect(frame, contains('Find: tina/chat-tui'));
        expect(frame, contains('› Chat interface'));
      }
      if (i == 2 || i == 4 || i == 7) {
        expect(frame, contains('Settings › Plugins › Chat interface'));
        expect(frame, contains('Esc back'));
      }
      if (i == 3) {
        expect(frame, contains('No matches'));
        expect(frame, contains('Esc clear'));
      }
      if (i == 5) {
        expect(frame, contains('Navigation'));
        expect(frame, isNot(contains('Type to filter')));
      }
    });
    expect(saved, isFalse);
    expect(config.readAsStringSync(), before);
  });

  test('compact navigation keeps the exit and cycles scopes both ways', () async {
    await drive([CharInput('goals'), tab, ControlKey(ControlCode.backtab),
      escape, escape], width: 40, height: 8, inspect: (i, frame) {
      expect(frame, contains(i == 0 || i == 4 ? 'Esc close' : 'Esc clear'));
      if (i == 1 || i == 3) expect(frame, contains('[session]'));
      if (i == 2) expect(frame, contains('[workspace]'));
    });
  });

  test('modified settings show explicit overrides and reset just the selected scope', () async {
    final (saved, _) = await drive([
      CharInput(' '), tab, escape, ArrowKey(ArrowDirection.left),
      ControlKey(ControlCode.ctrlR), escape,
    ], initialQuery: 'goals', inspect: (i, frame) {
      if (i == 2) {
        expect(frame, contains('Effective value'));
        expect(frame, contains('Overridden by session'));
      }
      if (i == 4) {
        expect(frame, contains('Settings · Modified'));
        expect(frame, contains('SESSION'));
        expect(frame, contains('› Goals'));
      }
    }, verify: (assembly) {
      final goal = assembly.settings.catalog['tina/goals/enabled'];
      expect(assembly.settings.hasOverride(goal, SettingScope.session), isFalse);
    });
    expect(saved, isTrue);
  });

  test('mouse selects a category and a scope in the painted wide layout', () async {
    final keys = <InputEvent>[escape, escape, escape];
    await drive(keys, inspect: (i, frame) {
      final lines = frame.split('\n');
      void click(String label) {
        final y = lines.indexWhere((line) => line.contains(label));
        expect(y, greaterThanOrEqualTo(0));
        keys[i] = MouseEvent(MouseAction.press, row: y, col: lines[y].indexOf(label));
      }
      if (i == 0) click('Limits');
      if (i == 1) {
        expect(frame, contains('Settings · Limits'));
        final y = lines.lastIndexWhere((line) => line.contains('workspace  '));
        keys[i] = MouseEvent(MouseAction.press, row: y, col: lines[y].lastIndexOf('workspace  '));
      }
      if (i == 2) expect(frame, contains('[workspace]'));
    });
  });

  test('pasting on the credential row cannot replace or disclose a secret', () async {
    final before = config.readAsStringSync();
    final (saved, output) = await drive([
      enter, down, PasteInput('accidental-secret'), save, escape, escape,
    ], initialQuery: 'custom');
    expect(saved, isFalse);
    expect(output, isNot(contains('accidental-secret')));
    expect(config.readAsStringSync(), before);
  });

  test('invalid URLs stay in the editor and F2 saves a corrected draft', () async {
    final (saved, output) = await drive([
      enter, down, down, enter, CharInput('file:///tmp/no'), enter,
      EditingKey(EditingAction.killToStart), CharInput('https://custom.example/v2'), enter,
      escape, enter, FunctionKey(FunctionKeyCode.f2), escape, escape,
    ], initialQuery: 'custom');
    expect(output, contains('Use http(s)'));
    expect(output, contains('Unsaved'));
    expect(output, contains('Keep editing'));
    expect(saved, isTrue);
    final values = ConfigDocument.open(config.path).table('providers')['custom'];
    expect(values['base_url'], 'https://custom.example/v2');
    expect(values['api_key'], 'original-secret');
  });

  test('clear credential requires confirmation and a saved draft', () async {
    final (saved, _) = await drive([
      enter, down, EditingKey(EditingAction.killToStart), down, enter, save, escape, escape,
    ], initialQuery: 'custom');
    expect(saved, isTrue);
    final values = ConfigDocument.open(config.path).table('providers')['custom'] as Map;
    expect(values.containsKey('api_key'), isFalse);
  });

  test('one alert hit, global target, retained search and restored session preference', () async {
    final (saved, _) = await drive([
      CharInput('terminal'), CharInput(' '), CharInput('alerts'),
      tab, CharInput(' '), escape, escape,
    ], inspect: (i, frame) {
      if (i == 0 || i == 6) {
        expect(frame, contains('Edit in [session]'));
        expect(frame, contains('› Models'));
        expect(frame, contains('Main model'));
      }
      if (i >= 3 && i <= 5) {
        expect(frame, contains('Find: terminal alerts  (1)'));
        expect(frame, contains('Edit in [global]'));
        expect(frame, matches(RegExp('Terminal alerts\\s+${i == 5 ? "Off" : "On"}')));
      }
    });
    expect(saved, isTrue);
    expect(ConfigDocument.open(config.path).table('terminal')['alerts'], false);
  });

  test('type-to-search never toggles a plugin while entering Plugin scopes', () async {
    final before = config.readAsStringSync();
    final (saved, output) = await drive([
      for (final c in 'plugin scopes'.split('')) CharInput(c),
      enter, escape, escape, escape,
    ]);
    expect(output, contains('✓ on in this scope'));
    expect(saved, isFalse);
    expect(config.readAsStringSync(), before);
  });

  test('direct plugin toggle and reset work across resizes without the grid', () async {
    final (saved, output) = await drive([
      CharInput('goals'), CharInput(' '), ControlKey(ControlCode.ctrlR), escape, escape,
    ], verify: (assembly) {
      final field = assembly.settings.catalog['tina/goals/enabled'];
      expect(assembly.settings.hasOverride(field, SettingScope.session), isFalse);
    });
    expect(saved, isTrue);
    expect(output, contains('Goals'));
    expect(output, isNot(contains('✓ on in this scope')));
  });

  test('thinking search focuses the validated provider control, never raw JSON', () async {
    final (saved, output) = await drive([
      CharInput('thinking'), enter, ArrowKey(ArrowDirection.right), escape, down, enter, escape, escape,
    ]);
    expect(saved, isFalse);
    expect(output, contains('› Thinking:'));
    expect(output, isNot(contains('{"reasoning_effort"')));
  });

  test('provider draft with a new model and a changed credential cancels as a unit', () async {
    final before = config.readAsStringSync();
    final (saved, output) = await drive([
      CharInput('Providers and models'), enter, CharInput('cust'),
      ArrowKey(ArrowDirection.right), down, enter, PasteInput('test-secret'), enter,
      for (var i = 0; i < 6; i++) down,
      enter, CharInput('extra|Extra'), enter,
      escape, // Back to the filtered provider list.
      escape, // Clear filter.
      escape, down, enter, // Discard both edits.
      escape, escape,
    ]);
    expect(saved, isFalse);
    expect(output, isNot(contains('test-secret')));
    expect(output, isNot(contains('original-secret')));
    expect(config.readAsStringSync(), before);
  });

  test('searching by a model name opens its row in the provider tree', () async {
    final (saved, output) = await drive([
      CharInput('Next'), enter, CharInput(' '), save, escape, escape,
    ]);
    expect(output, contains('Next'));
    expect(saved, isTrue);
    final provider = ConfigDocument.open(config.path).table('providers')['custom'];
    expect(provider['disabled_models'], contains('next'));
  });

  test('a model context window can be saved and reset independently', () async {
    final (saved, output) = await drive([
      CharInput('Next'), enter, enter,
      CharInput('0'), enter, // Invalid token count.
      EditingKey(EditingAction.killToStart), PasteInput('65,536'), enter,
      save, escape, escape,
    ]);
    expect(saved, isTrue);
    expect(output, contains('Enter a positive token count'));
    TinaConfig loaded() =>
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded().providers['custom']!.models!['next']!.contextWindow, 65536);
    expect(loaded().providers['custom']!.models!['original']!.contextWindow,
        256000);
    expect(loaded().providers['custom']!.disabledModels, {'hidden'});

    final (reset, _) = await drive([
      CharInput('Next'), enter, enter,
      EditingKey(EditingAction.killToStart), enter,
      save, escape, escape,
    ]);
    expect(reset, isTrue);
    expect(loaded().providers['custom']!.models!['next']!.contextWindow,
        256000);
    expect(ConfigDocument.open(config.path).table('providers')['custom'],
        isNot(contains('context_windows')));
  });

  test('Escape discards pending profile edits and a tentative theme', () async {
    final before = config.readAsStringSync();
    final (saved, _) = await drive([
      CharInput('Model profiles'), enter, CharInput('a'), CharInput('draft'), enter,
      escape, down, enter, escape, CharInput('theme'), enter, ArrowKey(ArrowDirection.right),
      escape, escape, escape,
    ]);
    expect(saved, isFalse);
    expect(config.readAsStringSync(), before);
  });

  test('standalone setup starts on the global default model and stays global', () async {
    await drive([tab, CharInput('theme'), enter, escape, escape, escape],
        configure: true, inspect: (i, frame) {
      expect(frame, contains('Edit in [global]'));
      if (i < 2) expect(frame, contains('› Default model'));
    });
  });

  test('temporary configuration is labeled during browsing and editing', () async {
    await drive([CharInput('theme'), enter, escape, escape, escape],
        temporary: true, inspect: (_, frame) {
      expect(frame, contains('Session only'));
    });
  });

  test('settings edits a masked credential, saves other tables unchanged',
      () async {
    final (saved, output) = await drive([
      CharInput('Providers and models'), enter, // providers
      ArrowKey(ArrowDirection.right), down, enter, // explicit API key editor
      EditingKey(EditingAction.killToStart), CharInput('new-secret'), enter, save,
      escape, escape,
    ]);
    expect(saved, isTrue);
    expect(output, isNot(contains('original-secret')));
    expect(output, isNot(contains('new-secret')));
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded.providers['custom']!.apiKey, 'new-secret');
    expect(loaded.plugins, [
      ...legacyProfilePlugins,
      'tina/chat-tui',
      'tina/session-controls',
    ]);
    expect(loaded.model, 'original');
  });

  test('explicitly applying a model addition preserves the current selection', () async {
    final (saved, _) = await drive([
      CharInput('Providers and models'), enter,
      ArrowKey(ArrowDirection.right),
      for (var i = 0; i < 7; i++) down, // Add model after three existing models.
      enter, CharInput('added|Added model'), enter,
      save, // Apply the provider draft.
      escape, escape, // Close Settings.
    ], verify: (assembly) {
      expect(assembly.host.model, 'custom/original');
    });
    expect(saved, isTrue);
    final loaded = loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded.model, 'original');
    expect(loaded.providers['custom']!.models!['added']!.name, 'Added model');
    final reopened = SessionAssembly.start(descriptors: descriptors,
        options: AssemblyOptions(configPath: config.path));
    final management = ConfigSettingsManagement(
        scopedSettings: reopened.settings,
        backend: reopened.settingsBackend,
        descriptors: descriptors);
    try {
      expect(reopened.host.model, 'custom/original');
      final draft = management.openDraft(SettingScope.global, providerCatalog: true);
      try {
        expect(modelChoices(draft, management.providers, reopened.host.model)!.refs,
            contains('custom/added'));
      } finally {
        management.closeDraft(draft);
      }
    } finally {
      management.close();
      reopened.close();
    }
  });

  test('adding a model preserves an implicitly configured default provider',
      () async {
    config.writeAsStringSync('''
[default]
provider = "custom"
model = "original"
[plugins]
enabled = []
''');
    const builtin = ProviderDescriptor(
        id: 'custom', name: 'Custom', wire: ProviderWire.openAiCompatible,
        baseUrl: 'https://custom.example', keyEnvVar: 'CUSTOM_API_KEY',
        keyStyle: ProviderKeyStyle.bearer,
        models: {
          'original': ModelInfo(id: 'original', name: 'Original',
              contextWindow: 8192, supportsTools: true),
          'next': ModelInfo(id: 'next', name: 'Next',
              contextWindow: 8192, supportsTools: true),
        });
    final (saved, _) = await drive([
      CharInput('Providers and models'), enter,
      ArrowKey(ArrowDirection.right),
      for (var i = 0; i < 6; i++) down,
      enter, CharInput('added|Added model'), enter,
      save, escape, escape,
    ], providerDescriptors: const [builtin]);
    expect(saved, isTrue);
    final loaded = loadTinaConfig(path: config.path,
        descriptors: const [builtin]).config;
    expect(loaded.model, 'original');
    expect(loaded.providers['custom']!.models, contains('added'));
    expect(loaded.providers['custom']!.disabledModels,
        isNot(contains('original')));
  });

  test('settings selects a channel independently of feature plugins', () async {
    final (saved, output) = await drive([
      CharInput('Permission prompts'), tab, enter,
      CharInput('External app'), enter,
      escape, escape, // close
    ]);
    expect(saved, true);
    expect(output, contains('Permission prompts'));
    expect(output, contains('This terminal'));
    expect(output, contains('External app'));
    expect(output, isNot(contains('Approval delivery')));
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded.approvalChannel, 'tina/approvals-stream');
    // The scoped write replaces the legacy enabled list with overrides.
    expect(loaded.plugins, [
      ...legacyProfilePlugins,
      'tina/chat-tui',
      'tina/session-controls',
    ]);
  });

  test('model choices omit disabled models and save the wire ID', () async {
    final (saved, output) = await drive([
      CharInput('Default model'), tab, enter,
      down, enter, // next
      escape, escape, // close
    ]);
    expect(saved, isTrue);
    expect(output, isNot(contains('Hidden')));
    expect(
        loadTinaConfig(path: config.path, descriptors: descriptors)
            .config
            .model,
        'next');
  });

  test('menus filter models and root actions by typing', () async {
    final (saved, _) = await drive([
      CharInput('Default model'), tab, enter,
      CharInput('Next'),
      enter,
      escape, escape,
    ]);
    expect(saved, true);
    expect(
        loadTinaConfig(path: config.path, descriptors: descriptors)
            .config
            .model,
        'next');
  });

  test('first-run model choice creates config without a stale-file error',
      () async {
    config.deleteSync();
    final (saved, output) = await drive([
      CharInput('Default model'), tab, enter,
      CharInput('claude-sonnet-4-6'),
      enter,
      escape, escape,
    ], providerDescriptors: configuredDescriptors());
    expect(saved, true);
    expect(config.existsSync(), true);
    expect(ConfigDocument.open(config.path).table('default')['model'],
        'claude-sonnet-4-6');
    expect(output, isNot(contains('Config changed on disk')));
    expect(output, contains('▸ anthropic/claude-sonnet-4-6'));
  });

  test('cancelling first-run model picker leaves config absent', () async {
    config.deleteSync();
    final (saved, output) = await drive([
      CharInput('Default model'),
      enter,
      escape,
      escape, escape,
    ], providerDescriptors: configuredDescriptors());
    expect(saved, false);
    expect(config.existsSync(), false);
    expect(output, isNot(contains('Could not apply setting')));
  });

  test('the default model picker chooses provider and model together',
      () async {
    config.writeAsStringSync('${config.readAsStringSync()}\n[providers.other]\n'
        'wire = "openai"\nbase_url = "https://other.example/v1"\n'
        'name = "Other Provider"\nmodels = ["org/model|Another model"]\n');
    final (saved, output) = await drive([
      CharInput('Default model'), tab, enter,
      CharInput('Other Provider'),
      enter,
      escape, escape,
    ]);
    expect(saved, true);
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded.providerId, 'other');
    expect(loaded.model, 'org/model');
    expect(output, contains('Choose default model'));
    expect(output, contains('org/model'));
  });

  test(
    'classifier timeout edits through Settings and persists globally',
    () async {
      final (saved, output) = await drive(
        [
          ControlKey(ControlCode.tab),
          ControlKey(ControlCode.tab), // global scope
          CharInput('classifier timeout'), enter,
          EditingKey(EditingAction.killToStart), CharInput('120'), enter,
          escape, escape,
        ],
        verify: (assembly) {
          final state = assembly.settings.read(classifierTimeoutSetting);
          expect(state.value, 120);
          expect(state.source, SettingScope.global);
          expect(
            assembly.tools.modePolicy.classifier!.timeout,
            const Duration(seconds: 120),
          );
        },
      );
      expect(saved, isTrue);
      expect(output, contains('Auto-approval classifier timeout'));
      final section =
          ConfigDocument.open(config.path).table('plugin_config')['tina/mode']
              as Map;
      expect(section['classifier_timeout_seconds'], 120);
    },
  );

  test('a model-ref setting opens the searchable model picker',
      () async {
    final (saved, output) = await drive([
      CharInput('approver model'), enter, // search finds the setting
      CharInput('Next'), enter, // filter and choose custom/next
      escape, escape, // close settings
    ], verify: (assembly) {
      final state = assembly.settings.read(profileApproverModelSetting);
      expect(state.value, 'custom/next');
      expect(state.source, SettingScope.session);
    });
    expect(saved, isTrue);
    expect(output, contains('Approver model'));
    expect(output, isNot(contains('Hidden')));
  });

  test('the chosen model-ref lands in the selected scope', () async {
    final (saved, _) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // global scope
      CharInput('approver model'), enter,
      CharInput('next'), enter,
      escape, escape,
    ], verify: (assembly) {
      final state = assembly.settings.read(profileApproverModelSetting);
      expect(state.value, 'custom/next');
      expect(state.source, SettingScope.global);
    });
    expect(saved, isTrue);
    final section = ConfigDocument.open(config.path)
        .table('plugin_config')['tina/providers'] as Map;
    expect(section['approver_model'], 'custom/next');
  });

  test('the model picker omits disabled models', () async {
    final (saved, output) = await drive([
      CharInput('approver model'), enter,
      CharInput('hidden'), // the disabled model matches nothing
      escape, // clear the picker filter
      escape, // cancel the picker
      escape, escape, // close settings
    ]);
    expect(saved, isFalse);
    expect(output, contains('no models match'));
    expect(output, isNot(contains('custom/hidden')));
    expect(output, isNot(contains('Hidden')));
    expect(config.readAsStringSync(), isNot(contains('approver_model')));
  });

  test('the current model stays pickable when unlisted', () async {
    config.writeAsStringSync(
        '${config.readAsStringSync()}\n[plugin_config."tina/providers"]\n'
        'approver_model = "custom/mystery"\n');
    final (saved, output) = await drive([
      CharInput('approver model'), enter,
      CharInput('mystery'), enter, // the unlisted current value still matches
      escape, escape,
    ], verify: (assembly) {
      final state = assembly.settings.read(profileApproverModelSetting);
      expect(state.value, 'custom/mystery');
      expect(state.source, SettingScope.session);
    });
    expect(saved, isTrue);
    expect(output, contains('mystery'));
  });

  test('without a model catalog the model-ref falls back to text',
      () async {
    // The provider exists but lists no models, and the descriptor carries
    // none either: the picker has nothing to offer.
    config.writeAsStringSync('''
[default]
provider = "custom"
model = "original"
[providers.custom]
wire = "openai"
base_url = "https://custom.example/v1"
api_key = "original-secret"
[plugins]
enabled = []
''');
    final (saved, output) = await drive([
      CharInput('approver model'), enter,
      CharInput('anthropic/claude-haiku'), // the raw text editor
      enter,
      escape, escape,
    ], providerDescriptors: const [], verify: (assembly) {
      final state = assembly.settings.read(profileApproverModelSetting);
      expect(state.value, 'anthropic/claude-haiku');
      expect(state.source, SettingScope.session);
    });
    expect(saved, isTrue);
    expect(output, isNot(contains('filter models')));
    expect(output, contains('anthropic/claude-haiku'));
  });

  test('without contributed editors the model-ref stays plain text',
      () async {
    final (saved, output) = await drive([
      CharInput('approver model'), enter,
      CharInput('custom/next'), // the built-in text editor
      enter,
      escape, escape,
    ], editors: const [], verify: (assembly) {
      final state = assembly.settings.read(profileApproverModelSetting);
      expect(state.value, 'custom/next');
      expect(state.source, SettingScope.session);
    });
    expect(saved, isTrue);
    expect(output, isNot(contains('filter models')));
  });

  test('provider tree checks models and preserves unrelated provider fields',
      () async {
    config.writeAsStringSync(config.readAsStringSync().replaceFirst(
        '[providers.custom]',
        '[providers.custom]\nrequests_per_minute = 7\n'
            'auth_token = "token-secret"\nunknown_option = "keep"'));
    final (saved, output) = await drive([
      CharInput('Providers and models'), enter,
      ArrowKey(ArrowDirection.right),
      down, down, down, down, // Original (after key, URL, separator)
      CharInput(' '), // disable Original
      down, down, CharInput(' '), // enable Hidden
      save,
      CharInput('Next'), enter, // choose replacement for disabled default
      escape, escape,
    ]);
    expect(saved, true);
    final document = ConfigDocument.open(config.path);
    final provider = document.table('providers')['custom'] as Map;
    expect(provider['disabled_models'], ['original']);
    expect(provider['requests_per_minute'], 7);
    expect(provider['unknown_option'], 'keep');
    expect(provider['auth_token'], 'token-secret');
    expect(output, isNot(contains('original-secret')));
    expect(output, isNot(contains('token-secret')));
    expect(output, contains('Providers & models'));
  });

  test('Escape discards credential and checkbox changes in the provider tree',
      () async {
    final before = config.readAsStringSync();
    final (saved, _) = await drive([
      CharInput('Providers and models'),
      enter,
      ArrowKey(ArrowDirection.right),
      down, enter,
      PasteInput('replacement'), enter,
      escape, escape, down, enter,
      escape, escape,
    ]);
    expect(saved, false);
    expect(config.readAsStringSync(), before);
  });
  test('plugin checkboxes filter namespaced IDs and save', () async {
    final (saved, _) = await drive([
      CharInput('Plugin scopes'),
      enter,
      ArrowKey(ArrowDirection.right), // workspace column
      ArrowKey(ArrowDirection.right), // global column
      CharInput('tina/pl'),
      CharInput(' '), // enable tina/plans at global scope
      escape, // clear the local plugin filter
      escape,
      escape, escape,
    ]);
    expect(saved, true);
    expect(ConfigDocument.open(config.path).table('plugins')['overrides'],
        containsPair('tina/plans', true));
    expect(
        loadTinaConfig(path: config.path, descriptors: descriptors)
            .config
            .plugins,
        [
          ...legacyProfilePlugins,
          'tina/chat-tui',
          'tina/session-controls',
          'tina/plans',
        ]);
  });

  test('Ctrl-S saves the generation form once',
      () async {
    var applications = 0;
    final (saved, output) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      CharInput('16384'),
      save,
      escape, escape,
    ], applyConfiguration: () {
      applications++;
      final loaded =
          loadTinaConfig(path: config.path, descriptors: descriptors).config;
      expect(
          generationFor(loaded, 'custom', 'original').maxOutputTokens, 16384);
    });
    expect(saved, true);
    expect(applications, 1);
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(generationFor(loaded, 'custom', 'original').maxOutputTokens, 16384);
    expect(output, contains('Output limit:'));
    expect(output, isNot(contains('thinking_budget')));
    final (_, reopened) = await drive([
      CharInput('Generation'), enter,
      escape,
      escape, escape,
    ]);
    expect(reopened, contains('16,384'));
  });

  for (final applyDraft in [true, false]) {
    test('generation and credential drafts ${applyDraft ? 'apply' : 'cancel'} together', () async {
      var applications = 0;
      final (saved, output) = await drive([
        CharInput('Providers and models'), enter,
        ArrowKey(ArrowDirection.right), down, enter, PasteInput('draft-secret'), enter,
        for (var i = 0; i < 7; i++) down, enter,
        CharInput('Generation'), enter, CharInput('16384'), enter,
        escape,
        if (applyDraft) save else ...[escape, escape, down, enter],
        escape, escape,
      ], applyConfiguration: () {
        applications++;
        final provider = loadTinaConfig(path: config.path, descriptors: descriptors).config.providers['custom']!;
        expect(provider.maxOutput, 16384);
        expect(provider.apiKey, 'draft-secret');
      });
      expect(output, isNot(contains('draft-secret')));
      expect(saved, applyDraft);
      expect(applications, applyDraft ? 1 : 0);
      final provider = loadTinaConfig(path: config.path, descriptors: descriptors).config.providers['custom']!;
      expect(provider.maxOutput, applyDraft ? 16384 : null);
      expect(provider.apiKey, applyDraft ? 'draft-secret' : 'original-secret');
    });
  }

  test('Escape cancels the generation section without touching disk', () async {
    final original = config.readAsStringSync();
    final (saved, _) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      CharInput('32768'),
      down,
      ArrowKey(ArrowDirection.right),
      escape, down, enter,
      escape, escape,
    ]);
    expect(saved, false);
    expect(config.readAsStringSync(), original);
  });

  for (final wire in ProviderWire.values) {
    test('one Thinking choice replaces incompatible old fields for $wire',
        () async {
      final providers = [
        ProviderDescriptor(
            id: 'custom',
            name: 'Custom',
            wire: wire,
            baseUrl: 'https://custom.example',
            keyEnvVar: 'CUSTOM_API_KEY',
            keyStyle: ProviderKeyStyle.bearer)
      ];
      if (wire != ProviderWire.openAiCompatible) {
        config.writeAsStringSync(config.readAsStringSync().replaceFirst(
            'model = "original"',
            'model = "original"\nthinking_budget = 4096'));
      }
      final (saved, _) = await drive([
        ControlKey(ControlCode.tab),
        ControlKey(ControlCode.tab), // file-backed generation edits need global
        CharInput('Generation'), enter,
        CharInput('16384'), down,
        // OpenAI starts Automatic (legacy numeric budget is unsupported).
        // Other wires display the existing Custom budget, wrapping to Automatic.
        if (wire != ProviderWire.openAiCompatible)
          ArrowKey(ArrowDirection.right),
        ArrowKey(ArrowDirection.right), // Off
        ArrowKey(ArrowDirection.right), // Low
        save, escape, escape,
      ], providerDescriptors: providers);
      expect(saved, true);
      final loaded =
          loadTinaConfig(path: config.path, descriptors: providers).config;
      final options = generationFor(loaded, 'custom', 'original');
      expect(options.reasoningEffort, 'low');
      expect(options.thinkingBudget, isNull);
      expect(options.maxOutputTokens, 16384);
      // Unrelated global settings remain on disk; this provider overrides them.
      if (wire != ProviderWire.openAiCompatible) {
        expect(loaded.thinkingBudget, 4096);
      }
    });
  }

  test(
      'Automatic thinking overrides inherited settings without manual clearing',
      () async {
    config.writeAsStringSync(config.readAsStringSync().replaceFirst(
        'model = "original"', 'model = "original"\nreasoning_effort = "high"'));
    final (saved, _) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      down,
      ArrowKey(ArrowDirection.right), // High -> Automatic
      save, escape, escape,
    ]);
    expect(saved, true);
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    final options = generationFor(loaded, 'custom', 'original');
    expect(options.reasoningEffort, isNull);
    expect(options.thinkingBudget, isNull);
  });

  test('generation preserves previously committed model settings', () async {
    final (saved, _) = await drive([
      CharInput('Default model'), tab, enter,
      CharInput('Next'), enter, escape, // Clear search, keep global.
      CharInput('Generation'), enter,
      CharInput('16384'), save,
      escape, escape, // close after committed edits
    ]);
    expect(saved, true);
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded.model, 'next');
    expect(loaded.providers['custom']!.maxOutput, 16384);
    expect(loaded.providers['custom']!.apiKey, 'original-secret');
  });

  test('GLM-5.3 shows its actual thinking levels and saves the request value',
      () async {
    config.writeAsStringSync(config
        .readAsStringSync()
        .replaceFirst('model = "original"', 'model = "glm-5.3-flashx"'));
    final (saved, output) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      down,
      ArrowKey(ArrowDirection.right), // Low, not Off
      ArrowKey(ArrowDirection.right), // High, not Medium
      ArrowKey(ArrowDirection.right), // Max
      save, escape, escape,
    ]);
    expect(saved, true);
    expect(output, contains('Thinking: Low'));
    expect(output, contains('Thinking: High'));
    expect(output, contains('Thinking: Max'));
    expect(output, isNot(contains('Thinking: Off')));
    expect(output, isNot(contains('Thinking: Medium')));
    final configNow =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    final request =
        generationFor(configNow, 'custom', configNow.model).openAi({});
    expect(request['reasoning_effort'], 'max');
    expect(request.containsKey('thinking_budget'), false);
  });

  test('an explicit limit wins over model metadata; Automatic restores it',
      () async {
    const providers = [
      ProviderDescriptor(
          id: 'custom',
          name: 'Custom',
          wire: ProviderWire.openAiCompatible,
          baseUrl: 'https://custom.example',
          keyEnvVar: 'CUSTOM_API_KEY',
          keyStyle: ProviderKeyStyle.bearer,
          models: {
            'original': ModelInfo(
                id: 'original',
                name: 'Original',
                contextWindow: 1000000,
                maxOutput: 32768,
                supportsTools: true)
          })
    ];
    await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      CharInput('16384'),
      save,
      escape, escape
    ], providerDescriptors: providers);
    var loaded =
        loadTinaConfig(path: config.path, descriptors: providers).config;
    expect(generationFor(loaded, 'custom', 'original').maxOutputTokens, 16384);
    await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      EditingKey(EditingAction.killToStart),
      save,
      escape, escape
    ], providerDescriptors: providers);
    loaded = loadTinaConfig(path: config.path, descriptors: providers).config;
    expect(generationFor(loaded, 'custom', 'original').maxOutputTokens, 32768);
  });

  test('Automatic output clears the override and uses the resolved default',
      () async {
    config.writeAsStringSync(config.readAsStringSync().replaceFirst(
        '[providers.custom]', '[providers.custom]\nmax_output = 16384'));
    final (saved, _) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      EditingKey(EditingAction.killToStart),
      save,
      escape, escape,
    ]);
    expect(saved, true);
    final loaded =
        loadTinaConfig(path: config.path, descriptors: descriptors).config;
    expect(loaded.providers['custom']!.maxOutput, isNull);
    expect(generationFor(loaded, 'custom', 'original').maxOutputTokens, isNull,
        reason: 'nothing derivable: the wire omits max_tokens');
  });

  test('Escape closes settings after accepted edits have saved', () async {
    final before = config.readAsStringSync();
    final (saved, _) = await drive([
      CharInput('Default model'), tab, enter,
      down,
      enter,
      escape, escape
    ]);
    expect(saved, isTrue);
    expect(config.readAsStringSync(), isNot(before));
    expect(
        loadTinaConfig(path: config.path, descriptors: descriptors)
            .config
            .model,
        'next');
  });

  test('generation edits at the cursor, accepts commas and stores an integer',
      () async {
    final (saved, output) = await drive([
      ControlKey(ControlCode.tab),
      ControlKey(ControlCode.tab), // file-backed generation edits need global
      CharInput('Generation'), enter,
      PasteInput('16,380'),
      ArrowKey(ArrowDirection.left),
      EditingKey(EditingAction.delete),
      CharInput('4'),
      save,
      escape, escape,
    ]);
    expect(saved, true);
    expect(output, contains('16,384'));
    expect(
        ConfigDocument.open(config.path).table('providers')['custom']
            ['max_output'],
        16384);
  });

  test('settings of a disabled plugin are hidden until it is enabled',
      () async {
    final (saved, output) = await drive([
      CharInput('Working context budget'), escape, escape,
    ]);
    expect(saved, isFalse);
    expect(output, contains('No matches'));
  });

  test('enabling a plugin reveals its settings in search', () async {
    config.writeAsStringSync('${config.readAsStringSync()}\n'
        '[plugins.overrides]\n"tina/dynamic-context" = true\n');
    final (saved, output) = await drive([
      CharInput('Working context budget'), escape, escape,
    ]);
    expect(saved, isFalse);
    expect(output, contains('Working context budget'));
  });

  test(
      'real settings reader receives bracketed paste and parks the cursor in the field',
      () async {
    final io = FakeIo();
    final screen = fakeScreen(io);
    final editor = LineEditor(screen: screen);
    final panel = SettingsPanel(screen, editor);
    Future<void> settle() async {
      for (var i = 0; i < 4; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    Future<void> key(InputEvent event) async {
      editor.inject(event);
      await settle();
    }

    void cursorAt(String visible, int offset) {
      final vt = VirtualTerminal(
          width: screen.layout.width, height: screen.layout.height);
      vt.feed(io.written.toString());
      final rows = List.generate(vt.height, vt.rowText);
      final row = rows.indexWhere((line) => line.contains(visible));
      expect(row, greaterThanOrEqualTo(0));
      expect(vt.cursorVisible, isTrue);
      expect(vt.cursorRow, row);
      expect(vt.cursorCol, rows[row].indexOf(visible) + offset);
    }

    final line = editor.readLine('> ');
    await settle();
    await key(CharInput('preserved draft'));
    final assembly = SessionAssembly.start(
        descriptors: descriptors,
        options: AssemblyOptions(configPath: config.path));
    final run = panel.run(
        management: ConfigSettingsManagement(
            descriptors: descriptors,
            scopedSettings: assembly.settings,
            backend: assembly.settingsBackend));
    void menuCursorHidden() {
      final vt = VirtualTerminal(
          width: screen.layout.width, height: screen.layout.height)
        ..feed(io.written.toString());
      expect(vt.cursorVisible, isFalse);
    }

    try {
      await settle();
      menuCursorHidden();
      screen.chat.writeln('Background output while settings are open');
      screen.input.repaint();
      panel.repaint();
      menuCursorHidden();
      await key(ControlKey(ControlCode.tab));
      await key(ControlKey(ControlCode.tab)); // global scope
      await key(CharInput('Turn token'));
      menuCursorHidden();
      await key(enter);
      // The scoped editor seeds the field with the resolved default (0),
      // unlike the legacy raw-table path which left it empty. Clear first.
      await key(EditingKey(EditingAction.killToStart));
      io.feedBytes('\x1b[200~1,234,567\x1b[201~'.codeUnits);
      await settle();
      expect(editor.editState.buffer, 'preserved draft');
      cursorAt('1,234,567', 9);
      await key(EditingKey(EditingAction.home));
      cursorAt('1,234,567', 0);
      await key(ArrowKey(ArrowDirection.right));
      cursorAt('1,234,567', 2); // Skip the displayed separator.
      await key(EditingKey(EditingAction.delete));
      await key(CharInput('9'));
      cursorAt('1,934,567', 3);
      // Resize while editing: the same digit must remain under the cursor.
      io.written.clear();
      screen.resize(ScreenLayout.fromSize(40, 8, split: false));
      editor.handleResize();
      panel.repaint();
      cursorAt('1,934,567', 3);
      await key(enter);
      menuCursorHidden();
      await key(escape);
      // Escape clears the filter, then closes the browser.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await key(escape);
      expect(await run.timeout(const Duration(seconds: 3)), true);
      expect(
          (VirtualTerminal(
                  width: screen.layout.width, height: screen.layout.height)
                ..feed(io.written.toString()))
              .cursorVisible,
          isTrue);
      expect(
          ConfigDocument.open(config.path).table('limits')['max_turn_tokens'],
          1934567);
      expect(editor.editState.buffer, 'preserved draft');
      await key(enter);
      expect(await line, 'preserved draft');
    } finally {
      panel.cancel();
      assembly.close();
      editor.close();
      screen.dispose();
      io.closeInput();
    }
  });


  group('the presets table', () {
    final left = ArrowKey(ArrowDirection.left);
    final right = ArrowKey(ArrowDirection.right);

    test('wide table shows the default and compact details show resolved fallbacks', () async {
      await drive([CharInput('Model profiles'), enter, tab, escape, escape, escape],
          inspect: (i, frame) {
        if (i == 2) {
          for (final label in ['NAME', 'MAIN', 'SUBAGENT', 'APPROVER', 'default', 'custom/original', 'inherits main']) {
            expect(frame, contains(label));
          }
        }
        if (i == 3) {
          expect(frame, contains('inherits main · custom/original'));
        }
      });
    });

    test('activating the three model cells writes through the picker; '
        'x clears back to the fallback', () async {
      final (_, output) = await drive([
        CharInput('Model profiles'), enter,
        CharInput('a'), // add
        CharInput('budget'), enter, // name
        enter, // main cell → picker
        CharInput('next'), enter, // custom/next
        right, enter, // subagent cell → picker
        CharInput('original'), enter, // custom/original
        right, enter, // approver cell → picker
        CharInput('next'), enter, // custom/next
        left, // back to the subagent cell
        CharInput('x'), // clear it to its fallback
        save, escape, escape,
      ]);
      final loaded =
          loadTinaConfig(path: config.path, descriptors: descriptors).config;
      expect(loaded.profilesTable, isTrue);
      expect(loaded.profiles['budget']!.main!.model, 'next');
      expect(loaded.profiles['budget']!.approver!.model, 'next');
      expect(loaded.profiles['budget']!.subagent, isNull,
          reason: 'the cleared leg follows its own fallback');
      // The cleared cell renders its marker.
      expect(output, contains('inherits main'));
      expect(output, contains('custom/next'));
    });

    test('rename: success persists with legs untouched', () async {
      final (_, output) = await drive([
        CharInput('Model profiles'), enter,
        CharInput('a'),
        CharInput('budget'), enter,
        enter, // main → picker
        CharInput('next'), enter,
        left, // name cell
        enter, // start the inline rename
        EditingKey(EditingAction.killToStart),
        CharInput('budget2'), enter,
        save, escape, escape,
      ]);
      final loaded =
          loadTinaConfig(path: config.path, descriptors: descriptors).config;
      expect(loaded.profiles.containsKey('budget'), isFalse);
      expect(loaded.profiles['budget2']!.main!.model, 'next',
          reason: 'the legs carry over untouched');
      expect(output, contains('budget2'));
    });

    test('rename to a taken name is refused inline; default counts',
        () async {
      final (_, output) = await drive([
        CharInput('Model profiles'), enter,
        CharInput('a'),
        CharInput('budget'), enter,
        left, // name cell
        enter, // rename
        EditingKey(EditingAction.killToStart),
        CharInput('default'), enter, // taken: the synthesized row
        escape, // cancel the rename
        save, escape, escape,
      ]);
      expect(output, contains('A profile named "default" already exists.'));
      final loaded =
          loadTinaConfig(path: config.path, descriptors: descriptors).config;
      expect(loaded.profiles.containsKey('budget'), isTrue,
          reason: 'the refused rename changed nothing');
      // The loader always synthesizes a resolvable `default`; the
      // refusal is about the AUTHORED table staying untouched.
      expect(config.readAsStringSync(), isNot(contains('[profiles.default]')));
    });

    test('duplicate copies model legs without changing the original', () async {
      config.writeAsStringSync('${config.readAsStringSync()}\n[profiles.work]\nmain = "custom/next"\n');
      final (saved, _) = await drive([
        CharInput('Model profiles'), enter, CharInput('c'), CharInput('copy'), enter,
        enter, CharInput('original'), enter, save, escape, escape,
      ]);
      expect(saved, isTrue);
      final profiles = loadTinaConfig(path: config.path, descriptors: descriptors).config.profiles;
      expect(profiles['work']!.main!.model, 'next');
      expect(profiles['copy']!.main!.model, 'original');
    });

    test('table edits persist to the config file and survive a restart',
        () async {
      // Session one: add a profile and pick its main model.
      final (saved, _) = await drive([
        CharInput('Model profiles'), enter,
        CharInput('a'),
        CharInput('durable'), enter,
        enter, // main → picker
        CharInput('next'), enter,
        save, escape, escape,
      ]);
      expect(saved, isTrue);
      // The FILE on disk changed (not a session override).
      final file = config.readAsStringSync();
      expect(file, contains('[profiles.durable]'));
      expect(file, contains('custom/next'));

      // Session two: a fresh panel over the same file renders the
      // persisted profile — the TUI restart reads it back.
      final (_, output2) = await drive([
        CharInput('Model profiles'), enter,
        escape, escape, escape,
      ]);
      expect(output2, contains('durable'));
      expect(output2, contains('custom/next'));
      expect(output2, isNot(contains('inherits default')),
          reason: 'the persisted main leg renders, not the fallback');
    });

    test('rename to the own current name is a no-op success', () async {
      final (_, _) = await drive([
        CharInput('Model profiles'), enter,
        CharInput('a'),
        CharInput('budget'), enter,
        left, // name cell
        enter, // rename (buffer starts as 'budget')
        enter, // commit unchanged
        save, escape, escape,
      ]);
      final loaded =
          loadTinaConfig(path: config.path, descriptors: descriptors).config;
      expect(loaded.profiles['budget'], isNotNull);
    });
  });
}
