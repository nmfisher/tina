/// The consult tool, in the order of its contract: validate before
/// anything is approved; nothing configured means nothing asked; a human
/// approves every consult as a confirmation (no always-allow, no
/// classifier); the subprocess gets the approved text verbatim; the
/// answer is advice. Nothing here invokes a real CLI: the approver and
/// the runner are fakes that record what they were asked.
library;

import 'dart:async';
import 'dart:io';

import 'package:tina_approvals/tina_approvals.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:test/test.dart';
import 'package:tina_consult/tina_consult.dart';

/// Records every approval ask and answers from a script.
final class _Approver {
  _Approver([this.decision = ApprovalDecision.allow]);
  ApprovalDecision decision;
  final asks = <Map<String, Object?>>[];
  int get calls => asks.length;

  Future<ApprovalDecision> call(
          {required String operation,
          required String target,
          required String reason,
          ApprovalKind kind = ApprovalKind.permission,
          bool humanOnly = false,
          Map<String, Object?> context = const {}}) async {
    asks.add({
      'operation': operation,
      'target': target,
      'reason': reason,
      'kind': kind,
      'humanOnly': humanOnly,
      'context': context,
    });
    return decision;
  }
}

/// Records every consult command and answers from a script.
final class _Runner {
  _Runner(this.run);
  ConsultRun run;
  final commands = <List<String>>[];
  int get calls => commands.length;

  String? prompt;
  Future<void>? cancelled;
  Future<ConsultRun> call(List<String> command, Duration timeout,
      {String? customPrompt, Future<void>? whenCancelled}) async {
    prompt = customPrompt;
    cancelled = whenCancelled;
    commands.add(command);
    return run;
  }
}

const _ok = ConsultRun(exitCode: 0, stdout: 'Use a bounded queue; the '
    'unbounded one is what leaks.');

ConsultPlugin plugin(_Approver approver, _Runner runner,
        {String model = 'codex/gpt-5', int noteAfter = 3}) =>
    ConsultPlugin(
        approve: approver.call,
        readModel: () => model,
        readNoteAfter: () => noteAfter,
        runner: runner.call);

void main() {
  test('custom command overrides a preset, shows argv and preserves payload', () async {
    final runner = _Runner(_ok);
    final approver = _Approver();
    const line = '/bin/custom --name "a  b" %prompt%';
    final tool = ConsultPlugin(approve: approver.call, readCommand: () => line,
        readModel: () => 'codex', runner: runner.call);
    const context = '    first\n\n  second  ';
    expect((await tool.execute({'question':'Why?', 'context':context})).isError, isFalse);
    expect(runner.commands.single, ['/bin/custom','--name','a  b','%prompt%']);
    expect(runner.prompt, contains(context));
    final fields = (tool.lastApprovalContext!['description'] as Map)['fields'] as Map;
    expect(fields['Command'], line);
    expect(fields['Payload'], runner.prompt);
    approver.decision = ApprovalDecision.allowAlways;
    expect((await tool.execute({'question':'Again?'})).isError, isTrue);
    expect(runner.calls, 1);
    for (final invalid in ['x | y', 'x > log', 'x %prompt% %prompt%', 'x "']) {
      expect(() => parseConsultCommand(invalid), throwsFormatException);
    }
  });

  group('before anything is approved', () {
    test('no consult model configured: honest error, nothing asked or run',
        () async {
      final approver = _Approver();
      final runner = _Runner(_ok);
      final result = await plugin(approver, runner, model: '')
          .execute({'question': 'How do I bound a queue?'});
      expect(result.isError, isTrue);
      expect(result.content, contains('No consult model configured'));
      expect(result.content, contains('Nothing was sent'));
      expect(result.content, contains('tina/consult/model'));
      expect(approver.calls, 0);
      expect(runner.calls, 0);
    });

    test('an unknown backend is refused by name, nothing asked', () async {
      final approver = _Approver();
      final runner = _Runner(_ok);
      final result = await plugin(approver, runner, model: 'gpt-5')
          .execute({'question': 'How do I bound a queue?'});
      expect(result.isError, isTrue);
      expect(result.content, contains('"gpt-5" is not a known backend'));
      expect(approver.calls, 0);
      expect(runner.calls, 0);
    });

    test('a question that leans on this session is a validation error that '
        'teaches the fix — before any approval', () async {
      final approver = _Approver();
      final runner = _Runner(_ok);
      final consult = plugin(approver, runner);
      for (final (question, context) in [
        ('Why does the file I just read fail?', null),
        ('What is wrong with my code?', null),
        ('As discussed above, which is right?', null),
        ('Which is right?', 'See above for the failing test.'),
        ('Why did the error change?', 'The output from the previous step is attached.'),
        ('Is this right?', 'It is from this session.'),
      ]) {
        final result = await consult.execute({
          'question': question,
          if (context != null) 'context': context,
        });
        expect(result.isError, isTrue, reason: question);
        expect(result.content, startsWith('The consult model cannot see this session'),
            reason: question);
        expect(result.content, contains('Include the relevant content inline'));
      }
      expect(approver.calls, 0);
      expect(runner.calls, 0);
      // A self-contained question that merely quotes a file's words passes.
      final fine = await consult.execute({
        'question': 'Why does this throw KeyError?',
        'context': 'the code:\nfor k in d: print(d[k + 1])\nthe error: KeyError: 2',
      });
      expect(fine.isError, isFalse);
      expect(approver.calls, 1);
    });

    test('a missing or malformed question is refused before anything', () async {
      final approver = _Approver();
      final runner = _Runner(_ok);
      final consult = plugin(approver, runner);
      expect((await consult.execute({})).content, contains('question is required'));
      expect((await consult.execute({'question': '   '})).isError, isTrue);
      expect((await consult.execute({'question': 'q', 'context': 42})).content,
          contains('context must be text'));
      expect(approver.calls, 0);
    });
  });

  group('the approval', () {
    test('denied: the result says so, nothing is invoked', () async {
      final approver = _Approver(ApprovalDecision.deny);
      final runner = _Runner(_ok);
      final result = await plugin(approver, runner).execute({
        'question': 'How do I bound a queue?',
        'context': 'Workers enqueue faster than they drain.',
      });
      expect(result.isError, isTrue);
      expect(result.content, contains('The user denied this consult'));
      expect(result.content, contains('nothing was sent to codex (gpt-5)'));
      expect(runner.calls, 0);
    });

    test('every ask is a confirmation, human-only, with the question and '
        'context verbatim and the model named', () async {
      final approver = _Approver();
      final runner = _Runner(_ok);
      await plugin(approver, runner).execute({
        'question': 'How do I bound a queue?',
        'context': 'Workers enqueue faster than they drain.',
      });
      final ask = approver.asks.single;
      expect(ask['kind'], ApprovalKind.confirmation,
          reason: 'Yes/No only: a confirmation cannot grant future requests');
      expect(ask['humanOnly'], isTrue, reason: 'no classifier in front of it');
      expect(ask['operation'], 'consult codex');
      expect(ask['target'], 'codex/gpt-5');
      expect(ask['reason'], contains('Send the question and context below to codex (gpt-5)?'));
      final context = ask['context'] as Map<String, Object?>;
      expect(context['consult_model'], 'codex/gpt-5');
      final description = context['description'] as Map<String, Object?>;
      expect(description['title'], 'Consult codex (gpt-5)');
      expect((description['fields'] as Map)['Payload'], consultPrompt(
          'How do I bound a queue?', 'Workers enqueue faster than they drain.'));
      expect((description['fields'] as Map)['Consult model'], 'codex (gpt-5)');
    });

    test('there is no approval channel: nothing is sent, honestly', () async {
      final runner = _Runner(_ok);
      final result = await ConsultPlugin(
              readModel: () => 'codex', runner: runner.call)
          .execute({'question': 'How do I bound a queue?'});
      expect(result.isError, isTrue);
      expect(result.content, contains('no approval channel'));
      expect(runner.calls, 0);
    });
  });

  group('the consult', () {
    test('granted: the subprocess gets the approved text verbatim — the '
        'exact prompt the approver saw — and the answer is advice', () async {
      final approver = _Approver();
      final runner = _Runner(_ok);
      final consult = plugin(approver, runner);
      final result = await consult.execute({
        'question': 'How do I bound a queue?',
        'context': 'Workers enqueue faster than they drain.',
      });
      expect(result.isError, isFalse);
      expect(runner.calls, 1);
      final command = runner.commands.single;
      expect(command.first, 'codex');
      expect(command, containsAllInOrder([
        'codex', 'exec', '--sandbox', 'read-only', '--skip-git-repo-check',
        '--ephemeral', '--ignore-user-config', '--ignore-rules',
        '--disable', 'shell_tool', '--disable', 'multi_agent',
        '--disable', 'plugins', 'web_search="disabled"',
        '--model', 'gpt-5', '--output-last-message', anything,
      ]));
      // The prompt is the one text the human approved: question and
      // context verbatim, nothing from the session.
      final prompt = command.last;
      expect(prompt, consult.lastPrompt);
      expect(prompt, contains('Question:\nHow do I bound a queue?'));
      expect(prompt, contains('Context:\nWorkers enqueue faster than they drain.'));
      expect(prompt, isNot(contains('session history')));
      // Advice, not instruction; says the user approved and that tina owns actions.
      expect(result.content, startsWith('Advice from codex (gpt-5), an external '
          'model consulted with the user\'s approval.'));
      expect(result.content, contains('you own what happens next'));
      expect(result.content, contains('Say in your reply that you consulted codex (gpt-5).'));
      expect(result.content, endsWith(_ok.stdout));
    });

    test('the antigravity line, and a model-less reference', () async {
      final runner = _Runner(_ok);
      await plugin(_Approver(), runner, model: 'antigravity/gemini-3')
          .execute({'question': 'Q'});
      final cmd = runner.commands.last;
      expect(cmd, containsAllInOrder(['agy', '--no-server',
          '--disable-slash-commands', '--settings', '--model',
          'gemini-3', '--print', anything]));
      expect(cmd[cmd.indexOf('--settings')+1], contains('read_file(*)'));
      expect(cmd[cmd.indexOf('--settings')+1], contains('command(*)'));
      await plugin(_Approver(), runner, model: 'codex').execute({'question': 'Q'});
      expect(runner.commands.last, isNot(contains('--model')));
    });

    test('a private home and just the selected credential', () {
      const parent = {'HOME':'/real', 'CODEX_HOME':'/history',
        'CODEX_API_KEY':'one', 'GEMINI_API_KEY':'two', 'OTHER_TOKEN':'secret'};
      final env = consultEnvironment('codex', '/isolated', parent);
      expect(env['HOME'], '/isolated');
      expect(env['TMPDIR'], '/isolated/tmp');
      expect(env['CODEX_HOME'], '/isolated/codex');
      expect(env['CODEX_API_KEY'], 'one');
      expect(env.containsKey('GEMINI_API_KEY'), isFalse);
      expect(env.containsKey('OTHER_TOKEN'), isFalse);
      final agy = consultEnvironment('agy', '/isolated', parent);
      expect(agy['GEMINI_API_KEY'], 'two');
      expect(agy.containsKey('CODEX_API_KEY'), isFalse);
    });

    // Some Linux containers have bwrap installed but disallow namespaces.
    final canSandbox = Platform.isMacOS ||
        (Platform.isLinux && File('/usr/bin/bwrap').existsSync() &&
            Process.runSync('/usr/bin/bwrap',
                ['--ro-bind', '/', '/', '/usr/bin/true']).exitCode == 0);
    test('real sandbox drains output and excludes caller files', () async {
      const timeout = Duration(seconds: 5);
      const payload = '  code\n\nx  y';
      final echo = await runConsultProcess(['/bin/cat'], timeout, customPrompt: payload);
      expect(echo.stdout, payload, reason: echo.stderr);
      final arg = await runConsultProcess(['/usr/bin/printf', '%s', '%prompt%'], timeout,
          customPrompt: payload);
      expect(arg.stdout, payload, reason: arg.stderr);
      for (var i = 0; i < 5; i++) {
        final run = await runConsultProcess(['/usr/bin/printf', '%65535s', 'a'], timeout);
        expect(run.exitCode, 0, reason: run.stderr);
        expect(run.stdout, hasLength(65535));
      }
      final outside = Directory.systemTemp.createTempSync('outside-consult-');
      addTearDown(() => outside.deleteSync(recursive: true));
      final marker = File('${outside.path}/marker')..writeAsStringSync('private');
      final read = await runConsultProcess(['/bin/cat', marker.path], timeout);
      expect(read.exitCode, isNot(0));
      expect(read.stdout, isEmpty);
    }, skip: !canSandbox);

    test('a CLI that is not installed is never run', () async {
      final result = await runConsultProcess(
          ['/missing/tina-consult-fixture'], const Duration(seconds: 2));
      expect(result.notFound, isTrue);
    });

    test('a CLI that is not installed, a timeout, a failure with stderr: '
        'honest errors, secrets swept, nothing invented', () async {
      final approver = _Approver();
      final missing = await plugin(approver, _Runner(const ConsultRun(
              exitCode: 127, stdout: '', stderr: 'codex: No such file', notFound: true)))
          .execute({'question': 'Q'});
      expect(missing.content, contains('is the codex CLI installed and on PATH?'));
      final slow = await plugin(approver, _Runner(const ConsultRun(
              exitCode: -9, stdout: '', timedOut: true)))
          .execute({'question': 'Q'});
      expect(slow.content, contains('exceeded 5 minutes and was killed'));
      final failed = await plugin(approver, _Runner(const ConsultRun(
              exitCode: 1, stdout: '', stderr: 'error: api_key=sk-abcd1234efgh was rejected')))
          .execute({'question': 'Q'});
      expect(failed.isError, isTrue);
      expect(failed.content, contains('returned exit code 1 with no answer'));
      expect(failed.content, isNot(contains('sk-abcd1234efgh')));
      expect(failed.content, contains('[redacted]'));
    });

    test('secrets in the answer are swept too, and a huge answer is clipped '
        'with an indicator', () async {
      final runner = _Runner(ConsultRun(
          exitCode: 0, stdout: 'token:abcdefghijklmnop here is the answer'));
      final consult = plugin(_Approver(), runner);
      final result = await consult.execute({'question': 'Q'});
      expect(result.content, isNot(contains('abcdefghijklmnop')));
      expect(result.content, contains('token:[redacted] here is the answer'));
      runner.run = ConsultRun(exitCode: 0, stdout: 'x' * (consultAnswerCap + 10));
      final clipped = await consult.execute({'question': 'Q'});
      expect(clipped.content, contains('[answer truncated at 64 KB'));
    });

    test('the codex output file is preferred over stdout', () async {
      final runner = _Runner(const ConsultRun(
          exitCode: 0,
          stdout: 'codex event stream noise',
          outputFileText: 'The final message.'));
      final result = await plugin(_Approver(), runner).execute({'question': 'Q'});
      expect(result.content, endsWith('The final message.'));
    });

    test('the turn\'s cancellation reaches the runner, and a stopped run '
        'is reported honestly', () async {
      final runner = _Runner(_ok);
      final consult = plugin(_Approver(), runner);
      final token = CancelToken();
      final ctx = TurnContext(token,
          input: const Input('go', id: 't1'), messages: const [],
          promptSections: [], pinnedTools: const []);
      consult.onInput(ctx);
      await consult.execute({'question': 'Q'}, whenCancelled: token.whenCancelled);
      expect(identical(runner.cancelled, token.whenCancelled), isTrue,
          reason: 'the plugin must hand the runner the turn\'s signal');
      runner.run = const ConsultRun(exitCode: -9, stdout: '', cancelled: true);
      final stopped = await consult.execute({'question': 'Q'});
      expect(stopped.isError, isTrue);
      expect(stopped.content, contains('The user stopped the turn'));
      expect(stopped.content, isNot(contains(_ok.stdout)));
    });

    test('stopping the turn terminates a running consult promptly',
        () async {
      final launched = Completer<void>();
      final token = CancelToken();
      final consult = ConsultPlugin(
        approve: _Approver().call,
        readCommand: () => '/bin/sleep 20',
        runner: (args, timeout, {customPrompt, whenCancelled}) async {
          launched.complete();
          return runConsultProcess(args, timeout,
              customPrompt: customPrompt, whenCancelled: whenCancelled);
        },
      );
      final pending = consult.execute({'question': 'How long?'},
          whenCancelled: token.whenCancelled);
      await launched.future;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final watch = Stopwatch()..start();
      token.cancel('user stop');
      final result = await pending;
      expect(watch.elapsedMilliseconds, lessThan(5000),
          reason: 'an approved process must terminate on stop, not at the '
              '5-minute timeout');
      expect(result.isError, isTrue);
      expect(result.content, contains('The user stopped the turn'));
    }, skip: !canSandbox);

    test('through the loop: stopping the turn while an approved consult '
        'runs cancels the turn promptly — the mounted executor hands the '
        'runner the turn\'s cancellation', () async {
      final launched = Completer<void>();
      final plugin = ConsultPlugin(
        approve: _Approver().call,
        readCommand: () => '/bin/sleep 2',
        runner: (args, timeout, {customPrompt, whenCancelled}) async {
          launched.complete();
          return runConsultProcess(args, timeout,
              customPrompt: customPrompt, whenCancelled: whenCancelled);
        },
      );
      final provider = ScriptedProvider([
        scriptedReply('',
            calls: [ToolUseBlock(id: 'a', name: 'consult', input: {'question': 'How long?'})]),
      ]);
      final loop = AgentLoop(provider: provider, plugins: [plugin]);
      loop.mountPlugin(plugin);
      final pending = loop.runTurn(const Input('start', id: 'one'));
      await launched.future;
      await Future<void>.delayed(const Duration(milliseconds: 250));
      final watch = Stopwatch()..start();
      loop.cancel('user stop');
      final outcome = await pending;

      expect(outcome.stopReason, StopReason.cancelled);
      expect(watch.elapsedMilliseconds, lessThan(1200),
          reason: 'An approved process should terminate promptly on stop.');
    }, skip: !canSandbox);
  });

  group('the counter', () {
    test('the note appears from the Nth consult in a turn, and resets per turn',
        () async {
      final runner = _Runner(_ok);
      final consult = plugin(_Approver(), runner, noteAfter: 3);
      final ctx = TurnContext(CancelToken(),
          input: const Input('go', id: 't1'), messages: const [],
          promptSections: [], pinnedTools: const []);
      consult.onInput(ctx);
      for (var i = 1; i <= 4; i++) {
        final result = await consult.execute({'question': 'Q$i'});
        expect(result.content, contains(_ok.stdout));
        if (i < 3) {
          expect(result.content, isNot(contains('consult #')));
        } else {
          expect(result.content, contains('this is consult #$i this turn'));
          expect(result.content, contains('tell the user directly'));
        }
      }
      // A new turn starts at zero.
      consult.onInput(ctx);
      final fresh = await consult.execute({'question': 'Q5'});
      expect(fresh.content, isNot(contains('consult #')));
      // 0 turns the note off.
      final off = plugin(_Approver(), runner, noteAfter: 0);
      for (var i = 0; i < 5; i++) {
        await off.execute({'question': 'Q'});
      }
      expect(off.execute({'question': 'Q'}), completion(isNot(isNull)));
    });

    test('through a real loop: the model calls consult, the result lands, '
        'the catalog surface carries the over-use text', () async {
      final runner = _Runner(_ok);
      final consult = plugin(_Approver(), runner, noteAfter: 2);
      final provider = ScriptedProvider([
        scriptedReply('',
            calls: [ToolUseBlock(id: 'c1', name: 'consult', input: {'question': 'Q1'})]),
        scriptedReply('',
            calls: [ToolUseBlock(id: 'c2', name: 'consult', input: {'question': 'Q2'})]),
        scriptedReply('done'),
      ]);
      final loop = AgentLoop(provider: provider, plugins: [consult]);
      loop.mountPlugin(consult);
      final outcome = await loop.runTurn(const Input('go', id: 't1'));
      final results = outcome.messages
          .expand((m) => m.content)
          .whereType<ToolResultBlock>()
          .map((b) => b.content)
          .toList();
      expect(results, hasLength(2));
      expect(results[0], isNot(contains('consult #')));
      expect(results[1], contains('this is consult #2 this turn'));
      // What the model sees: the tool is in the request with the
      // load-bearing description.
      final tool = provider.requests.first.tools.single;
      expect(tool.name, 'consult');
      expect(tool.description, contains('Over-use is preferred to under-use'));
      expect(tool.description, contains('no files, no session history, no prior conversation'));
      expect(tool.description, contains('shown to the user for approval before anything is sent'));
      expect(tool.description, contains('you still own every action'));
    });
  });

  test('the prompt and the framing, verbatim', () {
    expect(consultPrompt('Why?', ''), startsWith('Answer this question.'));
    expect(consultPrompt('Why?', '').contains('Context:'), isFalse);
    expect(consultPrompt(' Why? ', ' ctx '), contains('Question:\n Why? \n\nContext:\n ctx '));
    expect(adviceFraming(const ConsultModel('codex', null)),
        contains('Advice from codex, an external model'));
    expect(parseConsultModel('Codex/GPT-5 ')!.reference, 'codex/GPT-5');
    expect(parseConsultModel('codex/'), isNull);
    expect(parseConsultModel('codex/a/b'), isNull);
  });
}
