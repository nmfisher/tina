import 'dart:io';

import 'package:test/test.dart';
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

void main() {
  late Directory workspace;
  late Directory data;
  setUp(() {
    workspace = Directory.systemTemp.createTempSync('tina-efficient-');
    data = workspace.createTempSync('data-');
  });
  tearDown(() => workspace.deleteSync(recursive: true));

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
    expect(page.content, contains('next offset: 6000'));
    final err = await jobs
        .inspect({'job_id': id, 'action': 'output', 'stream': 'stderr'});
    expect(err.content, 'warning');
    jobs.cut(12);
    expect((await jobs.inspect({'job_id': id, 'action': 'output'})).isError,
        isTrue);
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
    expect(runner.requests.last.command, '/bin/echo');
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
