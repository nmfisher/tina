import 'package:tina_host/tina_host.dart';
import 'goals.dart';
import 'operations.dart' show goalExitCodes;

const goalOption = CliOption('goal',
    description:
        'Run without the TUI until the goal judge reports success; - reads stdin. '
        'Exit 70 = goal not verified or turn bound reached, 75 = judge '
        'unavailable (retry), 69 = a turn failed, 130 = cancelled.',
    valueName: 'TEXT|-',
    validate: _validateGoal);
const maxGoalTurnsOption = CliOption('max-goal-turns',
    description: 'Bound goal turns (requires --goal; otherwise unlimited).',
    valueName: 'N',
    validate: _validateTurns);

void _validateGoal(String text) {
  if (text.trim().isEmpty || text.trim().length > goalMaxTextLength) {
    throw FormatException('--goal must be 1–$goalMaxTextLength characters');
  }
}

void _validateTurns(String text) {
  final turns = int.tryParse(text);
  if (turns == null || turns < 1) {
    throw const FormatException('--max-goal-turns requires a positive integer');
  }
}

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
    final maxTurns = args[maxGoalTurnsOption];
    return CliSessionCommand(
      option: goalOption,
      readsStdin: readsStdin,
      operation: 'run',
      exitCodes: goalExitCodes,
      prepare: (readStdin) async {
        if (readsStdin) text = await readStdin();
        _validateGoal(text!);
        return {
          'text': text!,
          if (maxTurns != null) 'max_turns': int.parse(maxTurns)
        };
      },
    );
  },
);
