/// The consult tool at the assembly: on by default with no model, its
/// settings in the catalog, the tool pinned with the over-use text; and
/// headless, over a stream approval channel — no ask when nothing is
/// configured, a confirmation carrying the question verbatim when
/// something is, a denial that sends nothing, and an approval that runs
/// the configured CLI (here: not installed, so the honest error).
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
    ApprovalDecision answer = ApprovalDecision.deny;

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

    test('approved: the configured CLI runs — here the Antigravity CLI, '
        'which is not installed, so the result says so honestly', () async {
      final present = Process.runSync('sh', ['-c', 'command -v antigravity']);
      if (present.exitCode == 0) {
        markTestSkipped('antigravity is on PATH here; this test would '
            'consult a real model');
        return;
      }
      config.writeAsStringSync('[default]\nmodel = "scripted"\n'
          '[plugins]\nenabled = ["tina/consult"]\n'
          'approval_channel = "acme/messages"\n');
      final app = assemble();
      addTearDown(app.close);
      app.settings.set(consultModelSetting, 'antigravity', SettingScope.session);
      answer = ApprovalDecision.allow;
      final outcome = await app.host.send('ask');
      expect(requests, hasLength(1));
      expect(requests.single.kind, ApprovalKind.confirmation);
      final result = resultsOf(outcome);
      expect(result, contains('Consult of antigravity did not run'));
      expect(result, contains('is the antigravity CLI installed and on PATH?'));
      expect(result, contains('Nothing was consulted'));
    });
  });
}
