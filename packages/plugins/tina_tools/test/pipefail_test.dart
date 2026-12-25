/// Pipeline exit codes: the bash tool under pipefail where bash exists,
/// the one demotion (a producer cut short by its consumer is a note, not
/// a failure), the `/bin/sh` fallback, and the approval economy reading
/// the same script in both request forms — so the shell the tool picks
/// changes what a pipeline reports, never what is approved, remembered
/// or described.
library;

import 'package:tina_tools/src/read_only_commands.dart';
import 'package:tina_tools/tina_tools.dart';
import 'package:test/test.dart';

/// Records exactly what the tool handed the runner, then plays one
/// completed outcome.
final class _RecordingRunner implements ConfinedProcessRunner {
  _RecordingRunner(this._next);
  final CommandCompleted _next;
  String? command;
  List<String>? arguments;
  @override
  bool get confinesFilesystem => true;
  @override
  Future<RunOutcome> run(ProcessRequest request,
          {ProcessControl? control}) async {
    command = request.command;
    arguments = List.of(request.arguments);
    return _next;
  }
}

const _done = CommandCompleted(exitCode: 0, stdout: '', stderr: '');

ProcessRequest shell(String command, List<String> arguments) => (
      command: command,
      arguments: arguments,
      workingDirectory: null,
      environment: null,
      stdin: null,
      timeout: null,
    );

void main() {
  group('the result', () {
    const cut = CommandCompleted(exitCode: 141, stdout: 'y', stderr: '');

    test('without pipeline semantics 141 is what it always was: a failure',
        () {
      final result = processOutcomeResult(cut);
      expect(result.isError, isTrue);
      expect(result.content, startsWith('exit code: 141'));
      expect(result.content, isNot(contains('note:')));
    });

    test('any other non-zero exit under pipefail is still a failure', () {
      const failed = CommandCompleted(exitCode: 1, stdout: '', stderr: '');
      final result = processOutcomeResult(failed);
      expect(result.isError, isTrue);
      expect(result.content, 'exit code: 1');
    });
  });

  group('the request form', () {
    test('pipefail off: /bin/sh -c, as before, and the description says so',
        () async {
      final inner = _RecordingRunner(_done);
      final tool = BashTool(runner: inner, workingDirectory: '/tmp');
      expect(await tool.execute({'command': 'a | b'}), isNot(isNull));
      expect(inner.command, '/bin/sh');
      expect(inner.arguments, ['-c', 'a | b']);
      expect(tool.schema.description,
          contains('In a pipeline the exit code is the last command\'s.'));
      expect(tool.schema.description, isNot(contains('pipefail')));
    });

    test('pipefail on with bash present: bash -o pipefail -c, and the '
        'description tells the model what a pipeline reports', () async {
      final inner = _RecordingRunner(_done);
      final tool = BashTool(
          runner: inner,
          workingDirectory: '/tmp',
          pipefail: true,
          bashAvailable: () => true);
      await tool.execute({'command': 'make test | tail -5'});
      expect(inner.command, '/bin/bash');
      expect(approvalCommandText(shell(inner.command!, inner.arguments!)),
          'make test | tail -5');
      expect(inner.arguments, ['-o', 'pipefail', '-c', '${pipelineExitTrap}make test | tail -5$pipelineStatusCheck']);
      expect(tool.schema.description,
          contains('Pipelines report their failing stage\'s exit code '
              '(pipefail)'));
      expect(tool.schema.description, contains('is a note, not a failure'));
    });

    test('pipefail on without bash: the /bin/sh fallback, unchanged', () async {
      final inner = _RecordingRunner(_done);
      final tool = BashTool(
          runner: inner,
          workingDirectory: '/tmp',
          pipefail: true,
          bashAvailable: () => false);
      await tool.execute({'command': 'a | b'});
      expect(tool.schema.description, isNot(contains('pipefail')));
      expect(tool.schema.description, contains('last command'));
      expect(inner.command, '/bin/sh');
      expect(inner.arguments, ['-c', 'a | b']);
    });

    test('a configured bash shell takes pipefail under its own path', () async {
      final inner = _RecordingRunner(_done);
      final tool = BashTool(
          runner: inner,
          workingDirectory: '/tmp',
          shell: '/usr/bin/bash',
          pipefail: true,
          bashAvailable: () => true);
      await tool.execute({'command': 'a | b'});
      expect(inner.command, '/usr/bin/bash');
      expect(inner.arguments, ['-o', 'pipefail', '-c', '${pipelineExitTrap}a | b$pipelineStatusCheck']);
    });

    test('aggregate 141 without stage evidence remains a failure', () async {
      final inner = _RecordingRunner(const CommandCompleted(exitCode: 141, stdout: 'y', stderr: ''));
      final tool = BashTool(
          runner: inner,
          workingDirectory: '/tmp',
          pipefail: true,
          bashAvailable: () => true);
      final piped = await tool.execute({'command': 'yes | head -1'});
      expect(piped.isError, isTrue);
      expect(piped.content, startsWith('exit code: 141'));
      // The same exit from an unpiped command is not read with pipeline
      // semantics: nothing in the script could have produced it.
      final plain = await tool.execute({'command': 'exit 141'});
      expect(plain.isError, isTrue);
      expect(plain.content, startsWith('exit code: 141'));
      expect(plain.content, isNot(contains('note:')));
    });
  });

  group('the approval economy reads one script', () {
    final sh = shell('/bin/sh', ['-c', 'git status | head']);
    final bash = shell(
        '/bin/bash', shellArgumentsFor('git status | head', pipefail: true));

    test('both forms are shell strings carrying the same script', () {
      expect(shellScriptOf(sh), 'git status | head');
      expect(shellScriptOf(bash), 'git status | head');
      expect(isShellString(bash), isTrue);
      expect(shellStringOf(bash).pipefail, isTrue);
      expect(shellStringOf(sh).pipefail, isFalse);
      // Not a shell string: other options, a file, an exec request.
      expect(
          shellScriptOf(shell('/bin/bash', const ['-x', '-c', 'a'])),
          isNull);
      expect(shellScriptOf(shell('/bin/bash', const ['script.sh'])), isNull);
      expect(shellScriptOf(shell('/usr/bin/git', const ['status'])), isNull);
    });

    test('the approval text is the script, so saved approvals keep matching',
        () {
      expect(approvalCommandText(bash), 'git status | head');
      expect(approvalCommandText(sh), 'git status | head');
    });

    test('the approval question describes the command, not the shell', () {
      expect(describeCommandRequest(bash).title,
          describeCommandRequest(sh).title);
      expect(describeCommandRequest(bash).fields['Command'], 'git status | head');
      expect(describeCommandRequest(bash).fields.keys,
          describeCommandRequest(sh).fields.keys);
    });

    test('the certified readers parse the script in either form', () {
      final a = literalShellParts(
          shell('/bin/sh', const ['-c', 'echo "a b" | wc -c']));
      final b = literalShellParts(shell(
          '/bin/bash',
          shellArgumentsFor('echo "a b" | wc -c', pipefail: true)));
      expect(b, isNotNull);
      expect(
          [for (final part in b!) (part.words.join(' '), part.operator)],
          [for (final part in a!) (part.words.join(' '), part.operator)]);
    });
  });

  group('live, under the real runner', () {
    final hasBash = isExecutableFile('/bin/bash');
    Future<ToolResult> run(String command) => BashTool(
          runner: SandboxedProcessRunner(
            inner: const IoProcessRunner(),
            writableDirectories: WritableDirectories()..add('/'),
            commandApprover: (_, __) async => Approval.yes,
          ),
          pipefail: true,
          bashAvailable: () => true,
        ).execute({'command': command});

    test('explicit and final-stage failures keep their status', () async {
      for (final script in [
        'set -e; printf ok | cat; exit 141',
        'set -e; true | (exit 141)',
        'set -e; false | (exit 141) | true',
        'printf ok | cat; exit 141',
        'true | (exit 141)',
        'false | (exit 141) | true',
        'echo "|" && (exit 141)',
      ]) {
        final result = await run(script);
        expect(result.isError, isTrue, reason: script);
        expect(result.content, startsWith('exit code: 141'));
      }
    }, skip: hasBash ? false : 'no /bin/bash');

    test('errexit reports the cut without running subsequent commands', () async {
      final result = await run('set -eo pipefail; (exit 141) | true; echo unexpected');
      expect(result.isError, isFalse, reason: result.content);
      expect(result.content, contains('SIGPIPE (141)'));
      expect(result.content, isNot(contains('unexpected')));
      final failure = await run('set -e; false | true');
      expect(failure.content, startsWith('exit code: 1'));
    }, skip: hasBash ? false : 'no /bin/bash');

    test('the status check preserves positional arguments in EXIT traps',
        () async {
      final result = await run(r'''set -- original
trap 'echo "$1"' EXIT
true | true''');
      expect(result.content, endsWith('original'));
      expect(result.isError, isFalse);
    }, skip: hasBash ? false : 'no /bin/bash');

    test('a failing stage is the exit code the model sees', () async {
      final result = await run('false | true');
      expect(result.isError, isTrue);
      expect(result.content, startsWith('exit code: 1'));
    }, skip: hasBash ? false : 'no /bin/bash');

    // A stage ending 141 with every later stage at 0 — the shape a
    // SIGPIPE-cut producer has in production, where the launch trampoline
    // restores SIGPIPE's default disposition before exec. (This test has
    // no trampoline: the Dart VM ignores SIGPIPE and the child inherits
    // that, so a literal `yes | head -1` here ends 1 with "Broken pipe"
    // on stderr instead — a real failure, reported as one.)
    test('a 141 stage with the last command at 0 succeeds with the note',
        () async {
      final result = await run('(exit 141) | true');
      expect(result.isError, isFalse, reason: result.content);
      expect(result.content, startsWith('exit code: 0'));
      expect(result.content, contains('SIGPIPE (141)'));
    }, skip: hasBash ? false : 'no /bin/bash');

    test('without the trampoline a SIGPIPE-cut producer is a plain failure '
        '(exit 1, "Broken pipe"): not misreported as success', () async {
      final result = await run('yes | head -1');
      expect(result.isError, isTrue, reason: result.content);
      expect(result.content, startsWith('exit code: 1'));
      expect(result.content, contains('Broken pipe'));
    }, skip: hasBash ? false : 'no /bin/bash');

    test('the triage\'s shape: yes | head -1; false reports false\'s code',
        () async {
      final result = await run('yes | head -1; false');
      expect(result.isError, isTrue);
      expect(result.content, startsWith('exit code: 1'));
      expect(result.content, isNot(contains('note:')));
    }, skip: hasBash ? false : 'no /bin/bash');
  });
}
