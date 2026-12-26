/// Job records across a stop: a background job the model started is in
/// the session log as `tina/tools` state the moment it detaches; a
/// session resumed from that log — the previous process gone — describes
/// it honestly ("started before the last stop; no longer attached") and
/// checks its pid live, first while it runs, then after it is killed.
library;

import 'dart:io';

import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:test/test.dart';
import 'package:tina_tools/tina_tools.dart';

import 'support/human.dart';

String resultsOf(Outcome outcome) => outcome.messages
    .expand((m) => m.content)
    .whereType<ToolResultBlock>()
    .map((b) => b.content)
    .join('\n');

/// One turn that calls `process` on [jobId] and then answers.
List<List<StreamEvent>> askScript(String id, String jobId) => [
      scriptedReply('',
          calls: [
            ToolUseBlock(
                id: '$id-c',
                name: 'process',
                input: {'job_id': jobId, 'action': 'status'})
          ]),
      scriptedReply('done'),
    ];

void main() {
  late Directory ws;
  late Directory tina;
  setUp(() {
    ws = Directory.systemTemp.createTempSync('tina_job_records_ws_');
    tina = Directory.systemTemp.createTempSync('tina_job_records_tina_');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
    tina.deleteSync(recursive: true);
  });

  ToolsPlugin plugin() {
    final plugin = ToolsPlugin(
        workspaceRoot: ws.path, tinaDir: tina, osSandbox: false);
    plugin.processRunner.commandApprover = (_, __) async => Approval.yes;
    plugin.modePolicy.approvals = TestHuman(allow: true);
    return plugin;
  }

  test('a job running at the stop is in the log; a resumed session '
      'describes it, its pid checked live', () async {
    final started = plugin();
    final first = AgentLoop(
        provider: ScriptedProvider([
          scriptedReply('',
              calls: [
                ToolUseBlock(
                    id: 'c1',
                    name: 'bash',
                    input: {'command': 'sleep 30', 'background': true})
              ]),
          scriptedReply('server started'),
        ]),
        plugins: [started]);
    first.mountPlugin(started);
    final outcome =
        await first.runTurn(const Input('start the server', id: 't1'));
    final jobId = RegExp(r'Job ID: (\S+)\.')
        .firstMatch(resultsOf(outcome))!
        .group(1)!;
    // The log carries the record as tina/tools state, latest-wins.
    final entry = first.log
        .whereType<PluginStateEntry>()
        .where((e) => e.pluginId == 'tina/tools' && e.stateKey == jobRecordsKey)
        .last;
    final record = jobRecordsFrom(entry.value).single;
    expect(record.id, jobId);
    expect(record.command, 'sleep 30');
    expect(record.workspace, ws.resolveSymbolicLinksSync());
    expect(record.exited, isFalse);

    // The process stops here, with the job running: the log is all the
    // next process has. (The first plugin is closed at the end of the
    // test, after the resumed one has had its say.)
    addTearDown(started.closeSession);
    final resumed = plugin();
    final second = AgentLoop(
        provider: ScriptedProvider([...askScript('t2', jobId), ...askScript('t3', jobId)]),
        plugins: [resumed],
        seedLog: first.log);
    second.mountPlugin(resumed);
    addTearDown(resumed.closeSession);
    expect(resumed.processJobs.records.single.id, jobId,
        reason: 'mountOn restores the records');

    final whileRunning =
        await second.runTurn(const Input('how is the server?', id: 't2'));
    final text = resultsOf(whileRunning);
    expect(text, contains('Job $jobId started before the last stop'));
    expect(text, contains('): sleep 30. No longer attached (pid may not exist).'));
    expect(text, contains(record.pidStart == null
        ? 'Unable to verify the identity'
        : 'is still running. tina is no longer attached to it'));
    expect(text, contains('Do not automatically rerun the command.'));

    // The check is live: the previous process's job dies, and the same
    // question now says so.
    final sleepPid = record.pid;
    Process.killPid(sleepPid, ProcessSignal.sigkill);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final afterDeath = await second.runTurn(const Input('and now?', id: 't3'));
    expect(resultsOf(afterDeath), contains('is no longer running'));
  }, skip: Platform.isWindows, timeout: const Timeout(Duration(seconds: 60)));
}
