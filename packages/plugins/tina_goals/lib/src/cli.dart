import 'package:tina_host/tina_host.dart';
import 'goals.dart';
import 'operations.dart' show goalExitCodes;

const goalOption = CliOption('goal',
    description:
        'Run without the TUI until the goal judge reports success; - reads '
        'stdin, @FILE reads a file. Exit 70 = goal not verified or turn '
        'bound reached, 75 = judge unavailable (retry), 69 = a turn failed, '
        '130 = cancelled.',
    valueName: 'TEXT|-|@FILE',
    validate: _validateGoal);
const maxGoalTurnsOption = CliOption('max-goal-turns',
    description: 'Bound goal turns (requires --goal; otherwise unlimited).',
    valueName: 'N',
    validate: _validateTurns);

/// Parse-time check of the argument itself. `-` and `@FILE` name sources,
/// not text; the command's `prepare` reads those and checks what they hold.
void _validateGoal(String text) {
  if (text == '-' || text.startsWith('@')) return;
  _validateGoalText(text, '--goal');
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
/// rather not hold a pipe open.
String? goalFile(String value) =>
    value.startsWith('@') ? value.substring(1) : null;

final goalsCli = PluginCli(
  options: const [goalOption, maxGoalTurnsOption],
  validate: (args) {
    if (args.contains(maxGoalTurnsOption) && !args.contains(goalOption)) {
      throw const FormatException('--max-goal-turns requires --goal');
    }
  },
  sessionCommand: (args) {
    var text = args[goalOption];
    if (text == null) return null;
    final readsStdin = text == '-';
    final file = goalFile(text);
    final maxTurns = args[maxGoalTurnsOption];
    return CliSessionCommand(
      option: goalOption,
      readsStdin: readsStdin,
      operation: 'run',
      exitCodes: goalExitCodes,
      prepare: (readStdin, {readFile}) async {
        if (readsStdin) {
          text = await readStdin();
          _validateGoalText(text!, '--goal -');
        } else if (file != null) {
          if (readFile == null) {
            throw const FormatException('--goal @FILE is not available here');
          }
          if (file.isEmpty) {
            throw const FormatException('--goal @ needs a file path');
          }
          text = await readFile(file);
          _validateGoalText(text!, '--goal @$file');
        }
        return {
          'text': text,
          if (maxTurns != null) 'max_turns': int.parse(maxTurns)
        };
      },
    );
  },
);
