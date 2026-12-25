/// The consult tool at the assembly: on by default with no model, its
/// settings in the catalog, the tool pinned with the over-use text; and
/// headless, over a stream approval channel — no ask when nothing is
/// configured, a confirmation carrying the question verbatim when
/// something is, and per-call decisions without invoking a live CLI.
library;

import 'dart:async';
import 'dart:io';

import 'package:tina/session.dart';
import 'package:tina_approvals/tina_approvals.dart';
import 'package:tina_consult/tina_consult.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart' show PluginDefinition;
import 'package:tina_settings/tina_settings.dart';
import 'package:test/test.dart';

String resultsOf(Outcome outcome) => outcome.messages
    .expand((m) => m.content)
    .whereType<ToolResultBlock>()
    .map((b) => b.content)
    .join('\n');

void main() {
  late Directory root;
  late Directory workspace;
  late File config;
  setUp(() {
    root = Directory.systemTemp.createTempSync('tina-consult-');
    workspace = Directory('${root.path}/workspace')..createSync();
    config = File('${root.path}/config');
  });
  tearDown(() => root.deleteSync(recursive: true));

  /// A scripted model that consults once and answers.
  ScriptedProvider consulting() => ScriptedProvider([
        scriptedReply('',
            calls: [
              ToolUseBlock(id: 'c1', name: 'consult', input: {
                'question': 'How do I bound a queue?',
                'context': 'Workers enqueue faster than they drain.',
              })
            ]),
        scriptedReply('done'),
      ]);

  test('on by default; the settings are in the catalog with no model; the '
      'tool carries the over-use text', () async {
    config.writeAsStringSync('[default]\nmodel = "scripted"\n');
    final app = SessionAssembly.start(
        providerFactory: (_) => ScriptedProvider([]),
        options: AssemblyOptions(
            configPath: config.path, workingDirectory: workspace.path));
    addTearDown(app.close);
    final plugin = app.host.plugins.whereType<ConsultPlugin>().single;
    expect(app.settings.catalog[consultModelSetting.id], same(consultModelSetting));
    expect(app.settings.read(consultCommandSetting).value, '');
    expect(app.settings.catalog[consultCommandSetting.id], same(consultCommandSetting));
    expect(app.settings.read(consultModelSetting).value, '',
        reason: 'no consult model by default, deliberately');
    expect(app.settings.read(consultNoteAfterSetting).value, 3);
    final tool = plugin.tools.single;
    expect(tool.name, 'consult');
    expect(tool.description, contains('Over-use is preferred to under-use'));
    expect(tool.description, contains('no files, no session history'));
  });

  group('headless, over a stream approval channel', () {
    late StreamApprovalChannel channel;
    late List<ApprovalRequest> requests;
    late StreamSubscription sub;
    const answer = ApprovalDecision.deny;

    setUp(() {
      channel = StreamApprovalChannel(id: 'acme/messages');
      requests = [];
      sub = channel.requests.listen((request) {
        requests.add(request);
        channel.respond(request.id, answer);
      });
    });
    tearDown(() => sub.cancel());

    SessionAssembly assemble() => SessionAssembly.start(
        options: AssemblyOptions(
            configPath: config.path, workingDirectory: workspace.path),
        registerPlugins: (registry) => registry.registerDefinition(
            PluginDefinition<SessionPluginContext>(channel.id, (_) => channel,
                provides: [approvalChannel],
                description: 'Test plugin definition.')),
        providerFactory: (_) => consulting());

    test('no model configured: the honest error, and no ask at all', () async {
      config.writeAsStringSync('[default]\nmodel = "scripted"\n'
          '[plugins]\nenabled = ["tina/consult"]\n'
          'approval_channel = "acme/messages"\n');
      final app = assemble();
      addTearDown(app.close);
      final outcome = await app.host.send('ask');
      final result = resultsOf(outcome);
      expect(result, contains('No consult model configured'));
      expect(result, contains('Nothing was sent'));
      expect(requests, isEmpty, reason: 'nothing to approve');
    });

    test('a model configured: the ask is a confirmation with the question and '
        'context verbatim; denied sends nothing', () async {
      config.writeAsStringSync('[default]\nmodel = "scripted"\n'
          '[plugins]\nenabled = ["tina/consult"]\n'
          'approval_channel = "acme/messages"\n');
      final app = assemble();
      addTearDown(app.close);
      app.settings.set(consultModelSetting, 'codex/gpt-5', SettingScope.session);
      final outcome = await app.host.send('ask');
      expect(requests, hasLength(1));
      final ask = requests.single;
      expect(ask.kind, ApprovalKind.confirmation);
      expect(ask.operation, 'consult codex');
      expect(ask.target, 'codex/gpt-5');
      expect(ask.reason, contains('Send the question and context below to codex (gpt-5)?'));
      final description = Map<String, Object?>.from(ask.details['description'] as Map);
      expect((description['fields'] as Map)['Question'], 'How do I bound a queue?');
      expect((description['fields'] as Map)['Context'],
          'Workers enqueue faster than they drain.');
      expect(ask.details['consult_model'], 'codex/gpt-5');
      final result = resultsOf(outcome);
      expect(result, contains('The user denied this consult'));
      expect(result, contains('nothing was sent to codex (gpt-5)'));
    });

    test('a denied consult asks again for a different question', () async {
      config.writeAsStringSync('[default]\nmodel = "scripted"\n'
          '[plugins]\nenabled = ["tina/consult"]\n'
          'approval_channel = "acme/messages"\n');
      final app = assemble();
      addTearDown(app.close);
      app.settings.set(consultModelSetting, 'antigravity', SettingScope.session);
      final consult = app.host.plugins.whereType<ConsultPlugin>().single;
      for (final question in ['First?', 'Second?']) {
        final result = await consult.execute({'question': question});
        expect(result.isError, isTrue);
      }
      expect(requests, hasLength(2));
      expect(requests.last.kind, ApprovalKind.confirmation);
      expect(requests.last.target, 'antigravity');
    });
  });
}
