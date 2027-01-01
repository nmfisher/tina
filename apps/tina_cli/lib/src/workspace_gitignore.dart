/// Whether the workspace's `.tina/` directory is kept out of version
/// control, and the one-line fix when it is not.
///
/// Tina writes session logs, channel stores and the code graph under
/// `<workspace>/.tina/`. Those are local state: committing them is never
/// what a user wants, yet nothing forces the issue — a fresh clone of a
/// project without the entry silently gains a dirty tree on first launch.
/// The CLI asks once, before the first session, and does the edit itself
/// on a yes (an explicit request, so no approval round-trip).
///
/// The probe never spawns git for a directory that is not inside a
/// repository, and never reports a problem when the entry is already
/// covered — by any `.gitignore` on the path, a global excludes file or
/// `.git/info/exclude`; `git check-ignore` honours all of them.
library;

import 'dart:io';

import 'package:tina_tui/tina_tui.dart' show AskTerminal, StartupTerminal;

/// What the probe found.
enum GitignoreStatus {
  /// Not inside a git work tree (or git is unavailable): nothing to ask.
  notARepository,

  /// `.tina/` is already excluded by some ignore source.
  ignored,

  /// A repository, and `.tina/` would be committed.
  notIgnored,
}

/// Runs `git check-ignore` for `.tina/` in [workspace].
///
/// Exit codes carry the answer: `0` ignored, `1` not ignored, anything
/// else (not a repository, no git binary) means there is nothing to ask.
/// `-C` anchors the query to the workspace rather than the process's
/// cwd, so a `--cwd` launch from elsewhere is probed correctly.
///
/// The query keeps its trailing slash on purpose: for a directory that
/// does not exist yet, git answers `not ignored` for the bare name — it
/// cannot tell a file from a directory — but honours the pattern for
/// `name/`. The question is "would `.tina/` be committed", which is the
/// same before tina creates the directory as after.
GitignoreStatus probeGitignore(
  String workspace, {
  ProcessResult Function(String executable, List<String> arguments)?
      run,
}) {
  final execute = run ?? Process.runSync;
  final ProcessResult result;
  try {
    result = execute('git', [
      '-C',
      workspace,
      'check-ignore',
      '--quiet',
      '--',
      '.tina/',
    ]);
  } on ProcessException {
    return GitignoreStatus.notARepository;
  }
  return switch (result.exitCode) {
    0 => GitignoreStatus.ignored,
    1 => GitignoreStatus.notIgnored,
    _ => GitignoreStatus.notARepository,
  };
}

/// The line added to `.gitignore` for the workspace state directory.
const tinaGitignoreEntry = '.tina/';

/// Whether [gitignoreText] — a `.gitignore` file's whole content — already
/// excludes `.tina/` at the repository root, by any of the spellings git
/// treats the same: `.tina`, `.tina/`, `/.tina`, `/.tina/`. A negation
/// (`!.tina`) or a nested path (`sub/.tina`) does not count.
bool gitignoreCoversTina(String gitignoreText) {
  for (final raw in gitignoreText.split('\n')) {
    var line = raw.trim();
    if (line.isEmpty || line.startsWith('#') || line.startsWith('!')) {
      continue;
    }
    // Trailing spaces are ignored by git unless backslash-escaped.
    line = line.replaceFirst(RegExp(r'(?<!\\)\s+$'), '');
    line = line.replaceFirst(RegExp(r'^/'), '');
    if (line == '.tina' || line == '.tina/') return true;
  }
  return false;
}

/// The edited `.gitignore` content: [entry] appended to [current] as its
/// own last line. An unterminated last line is closed first, so the entry
/// never lands at the end of a comment or pattern.
String gitignoreWithEntry(
  String current,
  String entry, {
  String newline = '\n',
}) {
  final text = current.isEmpty
      ? ''
      : current.endsWith(newline)
          ? current
          : '$current$newline';
  return '$text$entry$newline';
}

/// Appends `.tina/` to `<workspace>/.gitignore`, creating the file when
/// absent. Returns the path written, or null when the entry was already
/// covered and nothing changed. A `.gitignore` that cannot be read or
/// written surfaces as the exception from the file API — the caller
/// reports it and continues; the session never depends on this edit.
String? ignoreTinaDirectory(String workspace, {String? entry}) {
  final line = entry ?? tinaGitignoreEntry;
  final file = File('$workspace${Platform.pathSeparator}.gitignore');
  final current = file.existsSync() ? file.readAsStringSync() : '';
  if (gitignoreCoversTina(current) && line == tinaGitignoreEntry) return null;
  file.writeAsStringSync(gitignoreWithEntry(current, line), flush: true);
  return file.path;
}

/// The question's wording. `.tina/` holds session logs, channel stores and
/// the code graph: machine-local, regenerated, and noise in a diff.
const gitignorePromptTitle = 'Keep .tina/ out of git?';
const gitignorePromptMessage =
    'This workspace is a git repository and .tina/ is not ignored. Tina keeps '
    'session history and indexes there — local state you would not commit. '
    'Add .tina/ to .gitignore?';

/// Probe [workspace] and, when `.tina/` would be committed, ask on
/// [startup] — opening one when the caller has none yet, as the resume
/// picker does — and add the entry on a yes. Returns the terminal to hand
/// to the app: [startup] unchanged when there was nothing to ask, the
/// dialog's terminal otherwise. A dismissed question leaves the file alone
/// and is never retried within the launch. A successful edit is its own
/// confirmation (the dialog was the notice); only failures are reported,
/// through [report] — the terminal is in the alt screen at that point, so
/// the caller may prefer to hold the line until the app has restored it.
///
/// Skipped without a question when the probe is not `notIgnored` — not a
/// repository, or already excluded by any ignore source.
Future<T?> offerGitignore<T extends AskTerminal>(
  String workspace, {
  T? startup,
  required T Function() open,
  void Function(String)? report,
  GitignoreStatus Function(String)? probe,
  String? Function(String)? ignore,
}) async {
  final status = (probe ?? probeGitignore)(workspace);
  if (status != GitignoreStatus.notIgnored) return startup;
  final terminal = startup ?? open();
  final bool? answer;
  try {
    answer = await terminal.askYesNo(
      title: gitignorePromptTitle,
      message: gitignorePromptMessage,
    );
  } on Object catch (e) {
    // A dialog that cannot run (no input backend) must not block startup:
    // release a terminal this call opened and carry on without the edit.
    if (startup == null) terminal.close();
    (report ?? stderr.writeln)('tina: could not ask about .gitignore ($e)');
    return startup;
  }
  if (answer == true) {
    try {
      (ignore ?? ignoreTinaDirectory)(workspace);
    } on FileSystemException catch (e) {
      (report ?? stderr.writeln)(
          'tina: could not update .gitignore (${e.osError?.message ?? e.message})');
    }
  }
  return terminal;
}

/// The production wiring: the resume picker's terminal type, opened with
/// the resolved backend when the launch has none yet.
Future<StartupTerminal?> offerGitignoreOnStartupTerminal(
  String workspace, {
  StartupTerminal? startup,
  String backend = 'auto',
}) =>
    offerGitignore(
      workspace,
      startup: startup,
      open: () => StartupTerminal.open(backend: backend),
    );
