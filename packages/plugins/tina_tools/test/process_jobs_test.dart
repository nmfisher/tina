import 'dart:async';
import 'dart:io';
import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_tools/tina_tools.dart';

void main() {
  test('detached job keeps stdout and stderr out of foreground output',
      () async {
    final dir = Directory.systemTemp.createTempSync('tina-job-output-');
    final jobs = ProcessJobs(const IoProcessRunner());
    addTearDown(() async {
      await jobs.close();
      dir.deleteSync(recursive: true);
    });
    final foreground = <String>[];
    final result = await jobs.run((
      command: '/bin/sh',
      arguments: [
        '-c',
        'while [ ! -f finish ]; do sleep 0.05; done; '
            'echo background-stdout; echo background-stderr >&2',
      ],
      workingDirectory: dir.path,
      environment: null,
      stdin: null,
      timeout: const Duration(seconds: 10),
    ),
        control: ProcessControl(
          background: true,
          onOutput: (text, {isError = false}) => foreground.add(text),
        )) as CommandRunning;
    File('${dir.path}/finish').writeAsStringSync('done');
    final completed = await jobs.inspect({
      'job_id': result.id,
      'action': 'wait',
      'wait_ms': 3000,
    });
    expect(completed.content, contains('background-stdout'));
    expect(completed.content, contains('background-stderr'));
    expect(completed.content, contains('exit code: 0'));
    expect(foreground, isEmpty,
        reason: 'a background job must stop reporting to its old tool call');
  }, skip: Platform.isWindows);

  for (final toolName in ['exec', 'bash']) {
    test(
        '$toolName background starts only after approval and remains inspectable',
        () async {
      final dir = Directory.systemTemp.createTempSync('tina-background-');
      final decision = Completer<Approval>();
      final asked = Completer<void>();
      final jobs = ProcessJobs(SandboxedProcessRunner(
        inner: const IoProcessRunner(),
        commandApprover: (_, __) {
          asked.complete();
          return decision.future;
        },
      ));
      addTearDown(() async {
        if (!decision.isCompleted) decision.complete(Approval.no);
        await jobs.close();
        dir.deleteSync(recursive: true);
      });
      const command =
          'echo started > started; while [ ! -f finish ]; do sleep 0.05; done; echo background-finished';
      final input = <String, dynamic>{
        'background': true,
        'timeout': 20,
        if (toolName == 'exec') ...{
          'program': '/bin/sh',
          'args': ['-c', command]
        } else
          'command': command,
      };
      final tool = toolName == 'exec'
          ? ExecTool(runner: jobs, workingDirectory: dir.path)
          : BashTool(runner: jobs, workingDirectory: dir.path);
      var returned = false;
      final run = tool.execute(input).then((result) {
        returned = true;
        return result;
      });
      await asked.future.timeout(const Duration(seconds: 3));
      expect(returned, false,
          reason: 'a pending approval is not a running background job');
      expect(File('${dir.path}/started').existsSync(), false);
      decision.complete(Approval.yes);
      final result = await run.timeout(const Duration(seconds: 3));
      expect(result.isError, false);
      final jobId =
          RegExp(r'Job ID: ([^ .\n]+)').firstMatch(result.content)!.group(1)!;
      expect((await jobs.inspect({'job_id': jobId})).content,
          contains('still running'));
      File('${dir.path}/finish').writeAsStringSync('done');
      expect(
          (await jobs.inspect(
                  {'job_id': jobId, 'action': 'wait', 'wait_ms': 3000}))
              .content,
          contains('background-finished'));
    });
  }

  test('background cannot bypass denial or invalid input', () async {
    final dir = Directory.systemTemp.createTempSync('tina-background-denied-');
    final jobs = ProcessJobs(SandboxedProcessRunner(
        inner: const IoProcessRunner(),
        approver: (_, __) async => Approval.no));
    addTearDown(() async {
      await jobs.close();
      dir.deleteSync(recursive: true);
    });
    final tool = BashTool(runner: jobs, workingDirectory: dir.path);
    for (final background in [true, 'true']) {
      final result = await tool
          .execute({'command': 'touch forbidden', 'background': background});
      expect(result.isError, true);
      expect(result.content, isNot(contains('Job ID:')));
      expect(File('${dir.path}/forbidden').existsSync(), false);
    }
  });

  for (final shutdown in [false, true]) {
    test(
        '${shutdown ? 'session shutdown' : 'explicit cancellation'} stops a detached real process',
        () async {
      final jobs = ProcessJobs(const IoProcessRunner());
      addTearDown(jobs.close);
      final pending = Completer<void>();
      final originalCancel = Completer<void>();
      final ready = Completer<int>();
      final run = jobs.run((
        command: '/bin/sh',
        arguments: ['-c', 'echo pid:\$\$; exec sleep 60'],
        workingDirectory: null,
        environment: null,
        stdin: null,
        timeout: const Duration(seconds: 70)
      ),
          control: ProcessControl(
              whenInputPending: pending.future,
              whenCancelled: originalCancel.future,
              isCancelled: () => originalCancel.isCompleted,
              onOutput: (text, {isError = false}) {
                final match = RegExp(r'pid:(\d+)').firstMatch(text);
                if (match != null && !ready.isCompleted)
                  ready.complete(int.parse(match[1]!));
              }));
      final pid = await ready.future.timeout(const Duration(seconds: 3));
      addTearDown(() => Process.killPid(pid, ProcessSignal.sigkill));
      pending.complete();
      final result = await run as CommandRunning;
      // Cancellation of the old foreground turn no longer owns this job.
      originalCancel.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect((await jobs.inspect({'job_id': result.id})).content,
          contains('still running'));
      if (shutdown) {
        await jobs.close();
      } else {
        final cancelled =
            await jobs.inspect({'job_id': result.id, 'action': 'cancel'});
        expect(cancelled.isError, true);
      }
      expect((await Process.run('kill', ['-0', '$pid'])).exitCode, isNot(0));
    });
  }

  test(
      'a real process survives new input and interruptible waits; result remains available',
      () async {
    final dir = Directory.systemTemp.createTempSync('tina-jobs-');
    final jobs = ProcessJobs(const IoProcessRunner());
    addTearDown(() async {
      await jobs.close();
      dir.deleteSync(recursive: true);
    });
    final pending = Completer<void>();
    final ready = Completer<void>();
    final running = jobs.run((
      command: '/bin/sh',
      arguments: [
        '-c',
        'echo ready; while [ ! -f "${dir.path}/finish" ]; do sleep 0.05; done; echo finished'
      ],
      workingDirectory: dir.path,
      environment: null,
      stdin: null,
      timeout: const Duration(seconds: 10)
    ),
        control: ProcessControl(
            whenInputPending: pending.future,
            onOutput: (text, {isError = false}) {
              if (text.contains('ready') && !ready.isCompleted)
                ready.complete();
            }));
    await ready.future.timeout(const Duration(seconds: 3));
    pending.complete();
    final result =
        await running.timeout(const Duration(seconds: 2)) as CommandRunning;
    expect(result.output, contains('ready'));
    expect((await jobs.inspect({'job_id': result.id})).content,
        contains('still running'));
    final nextInput = Completer<void>();
    final waiting = jobs.inspect({'job_id': result.id, 'action': 'wait'},
        control: ProcessControl(whenInputPending: nextInput.future));
    nextInput.complete();
    expect((await waiting.timeout(const Duration(seconds: 2))).content,
        contains('still running'));
    File('${dir.path}/finish').writeAsStringSync('finish');
    final complete =
        await jobs.inspect({'job_id': result.id, 'action': 'wait'});
    expect(complete.content, contains('exit code: 0'));
    expect(complete.content, contains('finished'));
  });

  test(
      'a new host message reaches the model while its actual process keeps running',
      () async {
    final dir = Directory.systemTemp.createTempSync('tina-job-host-');
    final tools = ToolsPlugin(
        workspaceRoot: dir.path,
        tinaDir: Directory('${dir.path}/.tina'),
        osSandbox: false);
    tools.processRunner.commandApprover = (_, __) async => Approval.yes;
    final ready = Completer<void>();
    final waitInput = <String, dynamic>{'action': 'wait'};
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(id: 'run', name: 'bash', input: {
          'command':
              'echo ready; while [ ! -f "${dir.path}/finish" ]; do sleep 0.05; done; echo completed',
        })
      ]),
      scriptedReply('I can answer while the command runs'),
      scriptedReply('',
          calls: [ToolUseBlock(id: 'wait', name: 'process', input: waitInput)]),
      scriptedReply('command completed'),
    ]);
    final host = Host.start(HostConfig(
        workingDirectory: dir.path,
        providerFactory: (_) => provider,
        plugins: [tools]));
    final subscription = host.session.loop.toolActivity.listen((event) {
      if (event is ToolOutput &&
          event.text.contains('ready') &&
          !ready.isCompleted) ready.complete();
    });
    addTearDown(() async {
      host.close();
      await tools.processJobs.close();
      await subscription.cancel();
      dir.deleteSync(recursive: true);
    });
    final first = host.send('start the command');
    await ready.future.timeout(const Duration(seconds: 3));
    expect(host.offerInput('check the README meanwhile'), true);
    expect((await first.timeout(const Duration(seconds: 3))).detail,
        contains('while the command runs'));
    expect(host.session.turns, hasLength(2));
    expect(File('${dir.path}/finish').existsSync(), false);
    final firstResult = host.session.loop
        .derive()
        .messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .first;
    final jobId = RegExp(r'Job ID: ([^ .\n]+)')
        .firstMatch(firstResult.content)!
        .group(1)!;
    waitInput['job_id'] = jobId;
    expect((await tools.processJobs.inspect({'job_id': jobId})).content,
        contains('still running'));
    File('${dir.path}/finish').writeAsStringSync('finish');
    expect((await host.send('get the result')).detail, 'command completed');
    final blocks = host.session.loop
        .derive()
        .messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>();
    expect(blocks.first.content, contains('Job ID: $jobId'));
    expect(blocks.last.content, contains('completed'));
  });


/// Job records: what a detached job leaves in the log, what a resumed
/// session can then say about it, and what a cut does to it.
group('job records', () {
  ProcessRequest sh(String script, {String? cwd}) => (
        command: '/bin/sh',
        arguments: ['-c', script],
        workingDirectory: cwd,
        environment: null,
        stdin: null,
        timeout: const Duration(seconds: 10),
      );

  test('a detached job is recorded while it runs, and its exit is kept',
      () async {
    final dir = Directory.systemTemp.createTempSync('tina-job-record-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final written = <List<JobRecord>>[];
    final jobs = ProcessJobs(const IoProcessRunner(),
        workspace: dir.path, currentSeq: () => 41)
      ..onChange = written.add;
    addTearDown(jobs.close);
    final running = await jobs.run(sh('sleep 0.4'),
        control: const ProcessControl(background: true)) as CommandRunning;
    final record = jobs.records.single;
    expect(record.id, running.id);
    expect(record.command, 'sleep 0.4');
    expect(record.workspace, dir.path);
    expect(record.seq, 41, reason: 'the log position the plugin supplies');
    expect(record.pid, greaterThan(0));
    expect(DateTime.tryParse(record.startedAt), isNotNull);
    expect(record.exited, isFalse);
    expect(written, isNotEmpty);
    // Round trip: the log keeps JSON.
    final back = jobRecordsFrom(jobRecordsValue(jobs.records));
    expect(back.single.toJson(), record.toJson());
    final status = await jobs
        .inspect({'job_id': running.id, 'action': 'wait', 'wait_ms': 3000});
    expect(status.content, contains('exit code: 0'));
    final exited = jobs.records.single;
    expect(exited.exitCode, 0);
    expect(exited.exitedAt, isNotNull);
  }, skip: Platform.isWindows);

  test('a job that never detached leaves no record', () async {
    final jobs = ProcessJobs(const IoProcessRunner())..onChange = (_) {};
    addTearDown(jobs.close);
    await jobs.run(sh('true'));
    expect(jobs.records, isEmpty);
  }, skip: Platform.isWindows);

  test('restore: a running record becomes a described job, its pid '
      'checked live; an exited record answers with its code', () async {
    final live = await Process.start('sleep', ['30']);
    addTearDown(() => live.kill(ProcessSignal.sigkill));
    final dead = await Process.start('true', []);
    final deadPid = dead.pid;
    await dead.exitCode;
    final jobs = ProcessJobs(const IoProcessRunner());
    addTearDown(jobs.close);
    jobs.restore([
      JobRecord(
          id: 'process-old-1',
          command: 'npm run dev',
          pid: live.pid,
          startedAt: '2026-12-19T10:00:00.000Z',
          workspace: '/work/app',
          seq: 3,
          pidStart: Platform.isLinux ? 1 : null,
          ),
      JobRecord(
          id: 'process-old-2',
          command: 'pytest',
          pid: deadPid,
          startedAt: '2026-12-19T09:00:00.000Z',
          workspace: '/work/app',
          seq: 7,
          exitCode: 3,
          exitedAt: '2026-12-19T09:05:00.000Z'),
    ]);
    // A pid alive but with another start time (Linux records it): the
    // job's process is gone, the pid is reused. Elsewhere the start time
    // is unknown and a live pid cannot establish identity.
    final reused = await jobs.inspect({'job_id': 'process-old-1'});
    expect(reused.isError, isFalse);
    expect(reused.content, contains('started before the last stop '
        '(2026-12-19T10:00:00.000Z, in /work/app): npm run dev'));
    expect(reused.content, contains('No longer attached (pid may not exist)'));
    expect(reused.content,
        contains(Platform.isLinux ? 'A different process now has pid' : 'Unable to verify the identity'));
    final unverified = JobRecord(id: 'legacy', command: 'sleep', pid: live.pid,
        startedAt: 'yesterday', workspace: '/work', seq: 8);
    jobs.restore([unverified]);
    expect(ProcessJobs.liveness(unverified).same, isFalse);
    final status = await jobs.inspect({'job_id': 'legacy'});
    expect(status.content, contains('Unable to verify the identity'));
    expect(status.content, isNot(contains('kill ')));
    final exited = await jobs.inspect({'job_id': 'process-old-2'});
    expect(exited.content, contains('exited with code 3 at 2026-12-19T09:05:00.000Z'));
    expect(exited.content, contains('No retained output'));
    jobs.loadRetainedOutput = (id) => id == 'process-old-2'
        ? const CommandCompleted(exitCode: 3, stdout: 'saved', stderr: '')
        : null;
    final saved = await jobs.inspect({'job_id': 'process-old-2'});
    expect(saved.content, contains('action="output"'));
    final output = await jobs.inspect({'job_id': 'process-old-2', 'action': 'output'});
    expect(output.content, contains('saved'));
    // The check is live: once the process dies, the answer changes.
    final gone = await jobs.inspect({'job_id': 'process-old-1', 'action': 'wait'});
    expect(gone.content, contains('started before the last stop'),
        reason: 'a restored job is described, never waited on');
    live.kill(ProcessSignal.sigkill);
    await live.exitCode;
    final after = await jobs.inspect({'job_id': 'process-old-1'});
    expect(after.content, contains('is no longer running'));
    expect(jobs.inspect({'job_id': 'process-nope'}),
        completion(isA<ToolResult>().having((r) => r.isError, 'isError', isTrue)));
  }, skip: Platform.isWindows);

  test('a cut drops the records at or after it and stops their live jobs',
      () async {
    final dir = Directory.systemTemp.createTempSync('tina-job-cut-');
    addTearDown(() => dir.deleteSync(recursive: true));
    var seq = 0;
    final jobs = ProcessJobs(const IoProcessRunner(),
        workspace: dir.path, currentSeq: () => seq++)
      ..onChange = (_) {};
    addTearDown(jobs.close);
    final kept = await jobs.run(sh('sleep 30'),
        control: const ProcessControl(background: true)) as CommandRunning;
    final dropped = await jobs.run(sh('sleep 30'),
        control: const ProcessControl(background: true)) as CommandRunning;
    expect(jobs.records.map((r) => r.id), [kept.id, dropped.id]);
    jobs.cut(jobs.records.last.seq);
    expect(jobs.records.map((r) => r.id), [kept.id]);
    final status = await jobs.inspect({'job_id': dropped.id});
    expect(status.isError, isTrue, reason: 'the record is gone with the cut');
    final still = await jobs.inspect({'job_id': kept.id});
    expect(still.isError, isFalse);
  }, skip: Platform.isWindows);
});
}
