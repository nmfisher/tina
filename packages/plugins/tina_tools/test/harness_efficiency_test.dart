import 'dart:io';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_tools/tina_tools.dart';
import 'package:tina_tools/src/toolchain_hints.dart';

class RecordingRunner implements ConfinedProcessRunner {
  final requests = <ProcessRequest>[];
  final controls = <ProcessControl?>[];
  RunOutcome outcome =
      const CommandCompleted(exitCode: 0, stdout: '', stderr: '');
  @override
  bool get confinesFilesystem => true;
  @override
  Future<RunOutcome> run(ProcessRequest request,
      {ProcessControl? control}) async {
    requests.add(request);
    controls.add(control);
    control?.onStarted?.call(1);
    return outcome;
  }
}

final class HugeResultPlugin extends AgentPlugin {
  @override
  String get id => 'test/huge-result';
  @override
  List<ToolSchema> get tools =>
      const [ToolSchema(name: 'huge', description: 'Fixture', inputSchema: {})];
  @override
  void mountOn(AgentLoop loop) => loop.registerExecutor(
      'huge', (_) async => ToolResult('A' * 50000 + '中' * 1000 + 'end'));
}

final class ChangeFilePlugin extends AgentPlugin {
  ChangeFilePlugin(this.file);
  final File file;
  @override
  String get id => 'test/change-file';
  @override
  void beforeToolCall(TurnContext c) {
    if (c.call?.id == 'a') file.writeAsStringSync('changed after prefetch');
  }
}

void main() {
  late Directory workspace;
  late Directory data;
  setUp(() {
    workspace = Directory.systemTemp.createTempSync('tina-efficient-');
    data = workspace.createTempSync('data-');
  });
  tearDown(() => workspace.deleteSync(recursive: true));

  test(
      'a plugin tool outside tina/tools is bounded and its output survives resume',
      () async {
    final tools = ToolsPlugin(
        workspaceRoot: workspace.path, tinaDir: data, osSandbox: false);
    final huge = HugeResultPlugin();
    final provider = ScriptedProvider([
      scriptedReply('',
          calls: [const ToolUseBlock(id: 'huge', name: 'huge', input: {})]),
      scriptedReply('done'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [tools, huge]);
    loop.mountPlugin(tools);
    loop.mountPlugin(huge);
    await loop.runTurn(const Input('get a large result', id: 'one'));
    final result = provider.requests.last.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .single;
    expect(utf8.encode(result.content).length, lessThanOrEqualTo(24000));
    final ref =
        RegExp(r'tool-output/\d+').firstMatch(result.content)!.group(0)!;
    expect(loop.derive().pluginStates['tina/tools']?[ref]?.value?['text'],
        'A' * 50000 + '中' * 1000 + 'end');
    final saved = loop.log;
    tools.closeSession();
    final resumedTools = ToolsPlugin(
        workspaceRoot: workspace.path, tinaDir: data, osSandbox: false);
    final resumed = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(
            id: 'page',
            name: 'read_tool_output',
            input: {'ref': ref, 'offset': 50000, 'max_output_chars': 1000})
      ]),
      scriptedReply('done'),
    ]);
    final restored =
        AgentLoop(provider: resumed, plugins: [resumedTools], seedLog: saved);
    restored.mountPlugin(resumedTools);
    addTearDown(resumedTools.closeSession);
    await restored.runTurn(const Input('read the retained output', id: 'two'));
    final page = resumed.requests.last.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .last;
    expect(page.content, startsWith('中'));
    expect(page.content, contains('next_offset:'));
    expect(utf8.encode(page.content).length, lessThanOrEqualTo(1000));
  });

  test(
      'ordinary model read batches share concurrent preparation, including duplicate reads',
      () async {
    File('${workspace.path}/a.txt').writeAsStringSync('first');
    File('${workspace.path}/b.txt').writeAsStringSync('second');
    final tools = ToolsPlugin(
        workspaceRoot: workspace.path, tinaDir: data, osSandbox: false);
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        const ToolUseBlock(id: 'a', name: 'read', input: {'filePath': 'a.txt'}),
        const ToolUseBlock(id: 'b', name: 'read', input: {'filePath': 'b.txt'}),
        const ToolUseBlock(
            id: 'again', name: 'read', input: {'filePath': 'a.txt'}),
      ]),
      scriptedReply('done'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [tools]);
    loop.mountPlugin(tools);
    addTearDown(tools.closeSession);
    await loop.runTurn(const Input('inspect files', id: 'one'));
    expect(tools.batchReadStats.prefetched, 2);
    expect(tools.batchReadStats.hits, 3);
    final results = provider.requests.last.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .toList();
    expect(results.map((r) => r.toolUseId), ['a', 'b', 'again']);
    expect(results[0].content, contains('first'));
    expect(results[1].content, contains('second'));
  });

  test(
      'a file changed by a preceding guard never returns its prefetched contents',
      () async {
    final file = File('${workspace.path}/a.txt')..writeAsStringSync('old');
    File('${workspace.path}/b.txt').writeAsStringSync('second');
    final tools = ToolsPlugin(
        workspaceRoot: workspace.path, tinaDir: data, osSandbox: false);
    final change = ChangeFilePlugin(file);
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        const ToolUseBlock(id: 'a', name: 'read', input: {'filePath': 'a.txt'}),
        const ToolUseBlock(id: 'b', name: 'read', input: {'filePath': 'b.txt'}),
      ]),
      scriptedReply('done'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [tools, change]);
    loop.mountPlugin(tools);
    addTearDown(tools.closeSession);
    await loop.runTurn(const Input('inspect files', id: 'one'));
    final results = provider.requests.last.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .toList();
    expect(results.first.content, contains('changed after prefetch'));
    expect(tools.batchReadStats.hits, 1);
  });

  test('large command output has a bounded preview and a pageable reference',
      () async {
    final runner = RecordingRunner()
      ..outcome = CommandCompleted(
          exitCode: 0,
          stdout: 'A' * 5000 + 'middle' + 'Z' * 5000,
          stderr: 'warning');
    final jobs = ProcessJobs(runner, currentSeq: () => 12);
    addTearDown(jobs.close);
    final result = await ExecTool(runner: jobs)
        .execute({'program': 'example', 'max_output_chars': 1000});
    expect(result.isError, isFalse);
    expect(result.content.length, lessThanOrEqualTo(1000));
    final id =
        RegExp(r'job_id: "([^"]+)"').firstMatch(result.content)!.group(1)!;
    final page = await jobs.inspect({
      'job_id': id,
      'action': 'output',
      'offset': 5000,
      'max_output_chars': 1000
    });
    expect(page.content, startsWith('middle'));
    expect(page.content, contains('next offset: 5968'));
    expect(utf8.encode(page.content).length, lessThanOrEqualTo(1000));
    final err = await jobs
        .inspect({'job_id': id, 'action': 'output', 'stream': 'stderr'});
    expect(err.content, 'warning');
    jobs.cut(12);
    expect((await jobs.inspect({'job_id': id, 'action': 'output'})).isError,
        isTrue);
  });

  test('large stdout and stderr previews preserve both ends and the reference',
      () async {
    final stdout = 'STDOUT_START\n${'中' * 5000}\nSTDOUT_END';
    final stderr = 'STDERR_START\n${'é' * 5000}\nSTDERR_END';
    final runner = RecordingRunner()
      ..outcome = CommandCompleted(exitCode: 3, stdout: stdout, stderr: stderr);
    final jobs = ProcessJobs(runner, currentSeq: () => 12);
    addTearDown(jobs.close);
    final result = await ExecTool(runner: jobs)
        .execute({'program': 'example', 'max_output_chars': 1000});
    expect(result.isError, isTrue);
    expect(utf8.encode(result.content).length, lessThanOrEqualTo(1000));
    expect(result.content, contains('exit code: 3'));
    for (final marker in [
      'STDOUT_START',
      'STDOUT_END',
      'STDERR_START',
      'STDERR_END'
    ]) {
      expect(result.content, contains(marker));
    }
    final id =
        RegExp(r'job_id: "([^"]+)"').firstMatch(result.content)!.group(1)!;
    final page = await jobs.inspect({
      'job_id': id,
      'action': 'output',
      'stream': 'stderr',
      'offset': stderr.length - 'STDERR_END'.length
    });
    expect(page.content, 'STDERR_END');
  });

  test('process output remains pageable after resume and timings are recorded',
      () async {
    final tools = ToolsPlugin(
        workspaceRoot: workspace.path,
        tinaDir: data,
        osSandbox: false,
        mode: PermissionMode.yolo);
    final provider = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(id: 'exec', name: 'exec', input: {
          'program': '/usr/bin/printf',
          'args': ['%s', '${'A' * 15000}middle${'Z' * 15000}'],
          'max_output_chars': 1000,
        }),
      ]),
      scriptedReply('done'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [tools]);
    loop.mountPlugin(tools);
    await loop.runTurn(const Input('capture command output', id: 'one'));
    final result = provider.requests.last.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .single;
    expect(result.isError, isFalse, reason: result.content);
    expect(result.timingsMs.keys, containsAll(['spawn', 'subprocess']));
    expect(result.content, contains('job_id: '));
    final id =
        RegExp(r'job_id: "([^"]+)"').firstMatch(result.content)!.group(1)!;
    final saved = loop.log;
    tools.closeSession();
    final resumedTools = ToolsPlugin(
        workspaceRoot: workspace.path,
        tinaDir: data,
        osSandbox: false,
        mode: PermissionMode.yolo);
    final resumed = ScriptedProvider([
      scriptedReply('', calls: [
        ToolUseBlock(id: 'page', name: 'process', input: {
          'job_id': id,
          'action': 'output',
          'offset': 15000,
          'max_output_chars': 1000,
        }),
      ]),
      scriptedReply('done'),
    ]);
    final restored =
        AgentLoop(provider: resumed, plugins: [resumedTools], seedLog: saved);
    restored.mountPlugin(resumedTools);
    addTearDown(resumedTools.closeSession);
    await restored.runTurn(const Input('read command output', id: 'two'));
    final page = resumed.requests.last.messages
        .expand((m) => m.content)
        .whereType<ToolResultBlock>()
        .last;
    expect(page.isError, isFalse, reason: page.content);
    expect(page.content, startsWith('middle'));
  });

  test('regex search matches source and bounds pathological matching',
      () async {
    final source = File('${workspace.path}/source.dart');
    source.writeAsStringSync('value123\nvalue456');
    final sandbox = SandboxedFileSystem(const IoFileSystem(),
        workspaceRoot: workspace.path, tinaDir: data);
    final tool = SearchTool(
        sandbox: sandbox,
        runner: RecordingRunner(),
        workspaceRoot: workspace.path);
    final result = await tool
        .execute({'path': source.path, 'query': r'value\d+', 'regex': true});
    expect(result.isError, isFalse, reason: result.content);
    expect(result.content, contains('source.dart:2: value456'));
    source.writeAsStringSync('a' * 20000);
    final pathological = await tool.execute({
      'path': source.path,
      'query': '(a+)+b',
      'regex': true
    }).timeout(const Duration(seconds: 5));
    expect(pathological.content,
        anyOf(contains('timed out'), contains('no matches')));
  });

  test('read-only system readers avoid approval after a workspace write grant',
      () async {
    final runner = RecordingRunner();
    final plan = SandboxPlan(
        workspaceRoot: workspace.path,
        tinaDir: data.path,
        childEnvironment: {
          'PATH': '/usr/bin:/bin',
          'HOME': workspace.path,
          'TMPDIR': workspace.path,
          'LANG': 'C'
        });
    var approvals = 0;
    final gate = SandboxedProcessRunner(
        inner: runner,
        plan: plan,
        workspaceRoot: workspace.path,
        mode: PermissionMode.auto,
        commandApprover: (_, __) async {
          approvals++;
          return Approval.yes;
        });
    gate.workspaceWriteGranted = () => true;
    final exec = ExecTool(runner: gate, workingDirectory: workspace.path);
    final bash = BashTool(runner: gate, workingDirectory: workspace.path);
    await exec.execute({
      'program': '/bin/echo',
      'args': ['hello']
    });
    await bash.execute({'command': '/bin/echo hello'});
    expect(approvals, 0);
    expect(runner.requests.last.command, canonicalSandboxPath('/bin/echo'));
    expect(
        runner.controls.every((control) =>
            control!.readOnly && control.workspaceWriteAllowed == false),
        isTrue);
    await exec.execute({
      'program': '/usr/bin/true',
      'env': {'PUB_CACHE': workspace.path},
      'workdir': '.'
    });
    expect(approvals, 1);
    expect(runner.requests.last.environment?['PUB_CACHE'], workspace.path);
    expect(runner.controls.last!.readOnly, isTrue);
    final blocked = await gate.run((
      command: '/bin/echo',
      arguments: ['hello'],
      workingDirectory: workspace.path,
      environment: null,
      stdin: null,
      timeout: null
    ), control: const ProcessControl(invocationEnvironment: {'PATH': '/tmp'}));
    expect(blocked, isA<CommandRefused>());
    expect(
        (await exec.execute({
          'program': 'true',
          'env': {'HOME': '/tmp'}
        }))
            .isError,
        isTrue);
    expect(
        (await exec.execute({'program': 'true', 'cwd': '.'})).isError, isTrue);
    expect(
        (await exec.execute({
          'program': 'true',
          'working_directory': '.',
          'workdir': '/tmp'
        }))
            .isError,
        isTrue);
  });

  test(
      'search respects enumeration, bounds long lines and skips protected data',
      () async {
    File('${workspace.path}/source.dart')
        .writeAsStringSync('start\n${'a' * 25000}MATCH\nend');
    File('${workspace.path}/ignored.dart').writeAsStringSync('MATCH');
    File('${data.path}/secret.dart').writeAsStringSync('MATCH secret');
    final runner = RecordingRunner()
      ..outcome = CommandCompleted(
          exitCode: 0,
          stdout:
              'source.dart\u0000${data.path.split('/').last}/secret.dart\u0000',
          stderr: '');
    final sandbox = SandboxedFileSystem(const IoFileSystem(),
        workspaceRoot: workspace.path, tinaDir: data);
    final tool = SearchTool(
        sandbox: sandbox, runner: runner, workspaceRoot: workspace.path);
    final result =
        await tool.execute({'query': 'MATCH', 'glob': '*.dart', 'context': 1});
    expect(result.isError, isFalse, reason: result.content);
    expect(result.content, contains('source.dart:2:'));
    expect(result.content, contains('MATCH'));
    expect(result.content, contains('source.dart:1:'));
    expect(result.content, isNot(contains('ignored.dart')));
    expect(result.content, isNot(contains('secret.dart')));
    expect(result.content.length, lessThan(1500));
    expect(runner.requests.single.arguments, contains('--exclude-standard'));
  });

  test('read_many returns independent ranges and bounds each long file',
      () async {
    File('${workspace.path}/a.txt').writeAsStringSync('first\nsecond\nthird');
    File('${workspace.path}/b.txt').writeAsStringSync('b' * 30000);
    final sandbox = SandboxedFileSystem(const IoFileSystem(),
        workspaceRoot: workspace.path, tinaDir: data);
    final tool = ReadManyTool(
        ReadTool(fs: sandbox, workspaceRoot: workspace.path),
        canReadConcurrently: (_) => true);
    final result = await tool.execute({
      'files': [
        {'filePath': 'a.txt', 'offset': 2, 'limit': 1},
        {'filePath': 'b.txt'}
      ]
    });
    expect(result.content, contains('2: second'));
    expect(result.content, isNot(contains('1: first')));
    expect(result.content, contains('b.txt'));
    expect(result.content, contains('truncated'));
    expect(result.content.length, lessThan(24000));
  });

  test('successful toolchain hints persist without saving arbitrary variables',
      () {
    final file = File('${data.path}/toolchain-hints.json');
    ToolchainHints(file, isProtected: (_) => false).remember({
      'env': {'PUB_CACHE': workspace.path, 'API_TOKEN': 'secret'}
    });
    final reopened = ToolchainHints(file, isProtected: (_) => false);
    expect(reopened.read(), {'PUB_CACHE': workspace.path});
    expect(file.readAsStringSync(), isNot(contains('secret')));
    expect(ToolchainHints(file, isProtected: (_) => true).read(), isEmpty);
  });
}
