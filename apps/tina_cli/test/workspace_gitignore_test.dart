import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/src/workspace_gitignore.dart';
import 'package:tina_tui/tina_tui.dart' show AskTerminal;

/// A throwaway git work tree per test, under the system temp dir.
Directory gitWorkspace() {
  final dir = Directory.systemTemp.createTempSync('tina-gitignore-');
  _git(dir, ['init', '--quiet']);
  addTearDown(() => dir.deleteSync(recursive: true));
  return dir;
}

void _git(Directory dir, List<String> args) {
  final result = Process.runSync('git', ['-C', dir.path, ...args]);
  if (result.exitCode != 0) {
    fail('git ${args.join(' ')} failed: ${result.stderr}');
  }
}

/// The startup terminal as the offer sees it: a scripted answer, a record
/// of what it was asked, whether it was closed, and whether it threw.
class _FakeTerminal implements AskTerminal {
  _FakeTerminal(this.answer, {this.throws = false});
  final bool? answer;
  final bool throws;
  final asked = <String>[];
  var closed = false;
  @override
  Future<bool?> askYesNo(
      {required String title, required String message, bool defaultYes = true}) async {
    if (throws) throw StateError('no input backend');
    asked.add(title);
    return answer;
  }

  @override
  void close() => closed = true;
}

void main() {
  group('probeGitignore', () {
    test('not a repository', () {
      final dir = Directory.systemTemp.createTempSync('tina-gitignore-');
      addTearDown(() => dir.deleteSync(recursive: true));
      expect(probeGitignore(dir.path), GitignoreStatus.notARepository);
    });

    test('repository without .gitignore: not ignored', () {
      final dir = gitWorkspace();
      expect(probeGitignore(dir.path), GitignoreStatus.notIgnored);
    });

    test('repository whose .gitignore lists .tina/: ignored', () {
      final dir = gitWorkspace();
      File('${dir.path}/.gitignore').writeAsStringSync('build/\n.tina/\n');
      expect(probeGitignore(dir.path), GitignoreStatus.ignored);
    });

    test('root-anchored and extensionless spellings count too', () {
      for (final line in ['/.tina/', '/.tina', '.tina']) {
        final dir = gitWorkspace();
        File('${dir.path}/.gitignore').writeAsStringSync('$line\n');
        expect(probeGitignore(dir.path), GitignoreStatus.ignored,
            reason: 'for $line');
      }
    });

    test('.git/info/exclude is honoured', () {
      final dir = gitWorkspace();
      File('${dir.path}/.git/info/exclude')
          .writeAsStringSync('.tina/\n', mode: FileMode.append);
      expect(probeGitignore(dir.path), GitignoreStatus.ignored);
    });

    test('a workspace nested under the repository root is probed', () {
      final root = gitWorkspace();
      final nested = Directory('${root.path}/packages/app')
        ..createSync(recursive: true);
      expect(probeGitignore(nested.path), GitignoreStatus.notIgnored);
      File('${root.path}/.gitignore').writeAsStringSync('packages/app/.tina/\n');
      expect(probeGitignore(nested.path), GitignoreStatus.ignored);
      // A root-level entry covers every nested workspace too.
      File('${root.path}/.gitignore').writeAsStringSync('.tina/\n');
      expect(probeGitignore(nested.path), GitignoreStatus.ignored);
    });

    test('a .gitignore that mentions a nested .tina does not cover the root',
        () {
      final dir = gitWorkspace();
      File('${dir.path}/.gitignore').writeAsStringSync('sub/.tina/\n');
      expect(probeGitignore(dir.path), GitignoreStatus.notIgnored);
    });

    test('a hand-tuned negation pattern still counts as handled', () {
      final dir = gitWorkspace();
      File('${dir.path}/.gitignore').writeAsStringSync('.tina/*\n!.tina/keep\n');
      // The user has deliberately configured .tina (keeping one file);
      // git reports the directory ignored, and tina has nothing to add.
      expect(probeGitignore(dir.path), GitignoreStatus.ignored);
    });

    test('the injected runner receives the anchored git invocation', () {
      final calls = <List<String>>[];
      probeGitignore('/some/workspace',
          run: (executable, arguments) {
        expect(executable, 'git');
        calls.add(arguments);
        return ProcessResult(1, 0, '', '');
      });
      expect(calls.single,
          ['-C', '/some/workspace', 'check-ignore', '--quiet', '--', '.tina/']);
    });

    test('a missing git binary is not a repository, never a crash', () {
      expect(
        probeGitignore('/anywhere',
            run: (executable, arguments) =>
                throw ProcessException('git', arguments, 'not found', 2)),
        GitignoreStatus.notARepository,
      );
    });
  });

  group('gitignoreCoversTina', () {
    test('the equivalent spellings', () {
      for (final text in [
        '.tina/\n',
        '.tina\n',
        '/.tina/\n',
        '/.tina\n',
        'build/\n\n# state\n.tina/   \n',
        '.tina/\r\n',
      ]) {
        expect(gitignoreCoversTina(text), isTrue, reason: 'for ${text.codeUnits}');
      }
    });
    test('comments, negations and nested paths do not count', () {
      for (final text in [
        '',
        '# .tina/\n',
        '!.tina/\n',
        'sub/.tina/\n',
        '.tina/file\n',
        'tina/\n',
        '.tina*.tmp\n',
      ]) {
        expect(gitignoreCoversTina(text), isFalse, reason: 'for "$text"');
      }
    });
  });

  group('gitignoreWithEntry', () {
    test('creates the first line for an empty file', () {
      expect(gitignoreWithEntry('', '.tina/'), '.tina/\n');
    });
    test('appends after a file that ends with a newline', () {
      expect(gitignoreWithEntry('build/\n', '.tina/'), 'build/\n.tina/\n');
    });
    test('closes an unterminated last line first', () {
      expect(gitignoreWithEntry('build/', '.tina/'), 'build/\n.tina/\n');
    });
    test('keeps a trailing comment from swallowing the entry', () {
      final text = gitignoreWithEntry('# local\n# notes', '.tina/');
      expect(text, '# local\n# notes\n.tina/\n');
    });
  });

  group('ignoreTinaDirectory', () {
    test('creates .gitignore when absent', () {
      final dir = Directory.systemTemp.createTempSync('tina-gitignore-');
      addTearDown(() => dir.deleteSync(recursive: true));
      final written = ignoreTinaDirectory(dir.path);
      expect(written, '${dir.path}/.gitignore');
      expect(File(written!).readAsStringSync(), '.tina/\n');
    });

    test('appends to an existing file and is a no-op the second time', () {
      final dir = Directory.systemTemp.createTempSync('tina-gitignore-');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/.gitignore').writeAsStringSync('build/\nnode_modules');
      ignoreTinaDirectory(dir.path);
      final file = File('${dir.path}/.gitignore');
      expect(file.readAsStringSync(), 'build/\nnode_modules\n.tina/\n');
      expect(ignoreTinaDirectory(dir.path), isNull);
      expect(file.readAsStringSync(), 'build/\nnode_modules\n.tina/\n');
    });

    test('leaves an existing entry alone whatever its spelling', () {
      final dir = Directory.systemTemp.createTempSync('tina-gitignore-');
      addTearDown(() => dir.deleteSync(recursive: true));
      File('${dir.path}/.gitignore').writeAsStringSync('/.tina\n');
      expect(ignoreTinaDirectory(dir.path), isNull);
      expect(File('${dir.path}/.gitignore').readAsStringSync(), '/.tina\n');
    });

    test('the result satisfies git itself', () {
      final dir = gitWorkspace();
      Directory('${dir.path}/.tina').createSync();
      File('${dir.path}/.tina/sessions.db').writeAsStringSync('x');
      expect(probeGitignore(dir.path), GitignoreStatus.notIgnored);
      ignoreTinaDirectory(dir.path);
      expect(probeGitignore(dir.path), GitignoreStatus.ignored);
    });
  });

  group('offerGitignore', () {
    late List<String> reported;
    setUp(() => reported = []);

    test('nothing to ask: no terminal opened, nothing written', () async {
      final dir = gitWorkspace();
      File('${dir.path}/.gitignore').writeAsStringSync('.tina/\n');
      final opened = <_FakeTerminal>[];
      final result = await offerGitignore(
        dir.path,
        open: () {
          final t = _FakeTerminal(true);
          opened.add(t);
          return t;
        },
        report: reported.add,
      );
      expect(result, isNull);
      expect(opened, isEmpty);
      expect(reported, isEmpty);
    });

    test('not a repository: same, never opens a terminal', () async {
      final dir = Directory.systemTemp.createTempSync('tina-gitignore-');
      addTearDown(() => dir.deleteSync(recursive: true));
      var opened = 0;
      expect(
        await offerGitignore(dir.path,
            open: () {
              opened++;
              return _FakeTerminal(true);
            },
            report: reported.add),
        isNull,
      );
      expect(opened, 0);
    });

    test('yes: opens a terminal, asks, writes the entry, hands it back',
        () async {
      final dir = gitWorkspace();
      final terminal = _FakeTerminal(true);
      final result = await offerGitignore(dir.path,
          open: () => terminal, report: reported.add);
      expect(result, same(terminal));
      expect(terminal.closed, isFalse);
      expect(terminal.asked, [gitignorePromptTitle]);
      expect(File('${dir.path}/.gitignore').readAsStringSync(), '.tina/\n');
      // The dialog was the notice; a successful edit says nothing more.
      expect(reported, isEmpty);
      expect(probeGitignore(dir.path), GitignoreStatus.ignored);
    });

    test('dismissed: the terminal stays for the app, the file is untouched',
        () async {
      final dir = gitWorkspace();
      final terminal = _FakeTerminal(null);
      final result = await offerGitignore(dir.path,
          open: () => terminal, report: reported.add);
      expect(result, same(terminal));
      expect(terminal.closed, isFalse);
      expect(File('${dir.path}/.gitignore').existsSync(), isFalse);
      expect(reported, isEmpty);
    });

    test('an explicit no leaves the file alone', () async {
      final dir = gitWorkspace();
      await offerGitignore(dir.path,
          open: () => _FakeTerminal(false), report: reported.add);
      expect(File('${dir.path}/.gitignore').existsSync(), isFalse);
    });

    test('reuses the resume picker terminal instead of opening another',
        () async {
      final dir = gitWorkspace();
      final existing = _FakeTerminal(true);
      final result = await offerGitignore(dir.path,
          startup: existing,
          open: () => fail('must not open a second terminal'),
          report: reported.add);
      expect(result, same(existing));
      expect(existing.asked, hasLength(1));
    });

    test('a dialog that cannot run releases a terminal it opened', () async {
      final dir = gitWorkspace();
      final terminal = _FakeTerminal(true, throws: true);
      final result = await offerGitignore(dir.path,
          open: () => terminal, report: reported.add);
      expect(result, isNull);
      expect(terminal.closed, isTrue);
      expect(File('${dir.path}/.gitignore').existsSync(), isFalse);
      expect(reported.single, startsWith('tina: could not ask about .gitignore'));
    });

    test('a dialog that cannot run keeps the picker terminal open', () async {
      final dir = gitWorkspace();
      final existing = _FakeTerminal(true, throws: true);
      final result = await offerGitignore(dir.path,
          startup: existing, open: () => fail('unused'), report: reported.add);
      expect(result, same(existing));
      expect(existing.closed, isFalse);
    });

    test('a write failure is reported and never throws', () async {
      final dir = gitWorkspace();
      final result = await offerGitignore(dir.path,
          open: () => _FakeTerminal(true),
          report: reported.add,
          ignore: (workspace) =>
              throw const FileSystemException('denied', '.gitignore'));
      expect(result, isNotNull);
      expect(reported.single, startsWith('tina: could not update .gitignore'));
    });
  });
}
