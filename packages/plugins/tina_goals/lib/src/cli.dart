import 'package:tina_host/tina_host.dart';
import 'goals.dart';
import 'operations.dart' show goalExitCodes;

const goalOption = CliOption('goal',
    description:
        'Run without the TUI until the goal judge reports success; - reads '
        'stdin, @FILE a file (relative to the process working directory), '
        '@@… a goal that starts with @. Exit 70 = goal not verified or turn '
        'bound reached, 75 = judge unavailable (retry), 69 = a turn failed, '
        '130 = cancelled.',
    valueName: 'TEXT|-|@FILE',
    validate: _validateGoal);
const maxGoalTurnsOption = CliOption('max-goal-turns',
    description: 'Bound goal turns (requires --goal; otherwise unlimited).',
    valueName: 'N',
    validate: _validateTurns);

/// Where a `--goal` value comes from: `-` is stdin; `@FILE` is a file, the
/// path as given (a relative one resolves against the process's working
/// directory, not `--cwd`); `@@…` is a goal that starts with a literal
/// `@`; anything else is the goal text.
({bool stdin, String? file, String text}) goalSource(String value) =>
    switch (value) {
      '-' => (stdin: true, file: null, text: ''),
      _ when value.startsWith('@@') =>
        (stdin: false, file: null, text: value.substring(1)),
      _ when value.startsWith('@') =>
        (stdin: false, file: value.substring(1), text: ''),
      _ => (stdin: false, file: null, text: value),
    };

/// Parse-time check of the argument itself. `-` and `@FILE` name sources
/// whose content the command's `prepare` reads and checks; `@@…` is text,
/// checked here like a plain goal.
void _validateGoal(String value) {
  final source = goalSource(value);
  if (source.stdin || source.file != null) return;
  _validateGoalText(source.text, '--goal');
}

/// The goal text, wherever it came from; [from] names the source so an
/// empty file is reported as the file's problem.
void _validateGoalText(String text, String from) {
  if (text.trim().isEmpty || text.trim().length > goalMaxTextLength) {
    throw FormatException('$from must be 1–$goalMaxTextLength characters');
  }
}

void _validateTurns(String text) {
  final turns = int.tryParse(text);
  if (turns == null || turns < 1) {
    throw const FormatException('--max-goal-turns requires a positive integer');
  }
}

/// `--goal @FILE`: the path a value names, or null for a literal or for
/// `-` (stdin) — sugar over `--goal - < FILE` for a harness that would
/// rather not hold a pipe open. See [goalSource] for the whole rule.
String? goalFile(String value) => goalSource(value).file;

final goalsCli = PluginCli(
  options: const [goalOption, maxGoalTurnsOption],
  validate: (args) {
    if (args.contains(maxGoalTurnsOption) && !args.contains(goalOption)) {
      throw const FormatException('--max-goal-turns requires --goal');
    }
  },
  sessionCommand: (args) {
    final value = args[goalOption];
    if (value == null) return null;
    final source = goalSource(value);
    final maxTurns = args[maxGoalTurnsOption];
    return CliSessionCommand(
      option: goalOption,
      readsStdin: source.stdin,
      operation: 'run',
      exitCodes: goalExitCodes,
      prepare: (readStdin, {readFile}) async {
        var text = source.text;
        var from = '--goal';
        if (source.stdin) {
          text = await readStdin();
          from = '--goal -';
        } else if (source.file case final file?) {
          if (readFile == null) {
            throw const FormatException('--goal @FILE is not available here');
          }
          if (file.isEmpty) {
            throw const FormatException('--goal @ needs a file path');
          }
          text = await readFile(file);
          from = '--goal @$file';
        }
        // Checked again whatever the source: prepare is also the API by
        // which another host hands a command its text.
        _validateGoalText(text, from);
        return {
          'text': text,
          if (maxTurns != null) 'max_turns': int.parse(maxTurns)
        };
      },
    );
  },
);
