enum CliValue { none, required, optional }

enum CliCompletion { none, file, directory }

/// Startup metadata available before a plugin or session exists. The application
/// owns parsing and process I/O; the agent loop does not know about CLI flags.
final class CliOption {
  const CliOption(
    this.name, {
    required this.description,
    this.abbreviation,
    this.value = CliValue.required,
    this.valueName = 'VALUE',
    this.choices = const [],
    this.completion = CliCompletion.none,
    this.validate,
  });
  final String name;
  final String description;
  final String? abbreviation;
  final CliValue value;
  final String valueName;
  final List<String> choices;
  final CliCompletion completion;
  final void Function(String)? validate;
  String get flag => '--$name';
  List<String> get spellings =>
      [flag, if (abbreviation != null) '-$abbreviation'];
}

/// Declaration objects are keys, so consumers do not repeat flag names.
final class CliArguments {
  CliArguments(Map<CliOption, String?> values)
      : _values = Map.unmodifiable(values);
  final Map<CliOption, String?> _values;
  bool contains(CliOption option) => _values.containsKey(option);
  String? operator [](CliOption option) => _values[option];
}

final class PluginCli {
  const PluginCli({required this.options, this.validate, this.sessionCommand});
  final List<CliOption> options;
  final void Function(CliArguments)? validate;

  /// Selects a command without constructing plugins or performing I/O.
  final CliSessionCommand? Function(CliArguments)? sessionCommand;
}

/// CLI input preparation for a registered session operation. No live plugin or
/// execution callback crosses into the CLI; any controller can invoke the same
/// operation through its session connection.
final class CliSessionCommand {
  const CliSessionCommand({
    required this.option,
    required this.operation,
    required this.prepare,
    this.readsStdin = false,
    this.exitCodes = const {},
  });
  final CliOption option;
  final bool readsStdin;
  final String operation;

  /// Runs before session construction, with the CLI's text sources:
  /// [readStdin] reads standard input whole, [readFile] a file whole (a
  /// `@FILE` value, say). The CLI owns the process and reports an
  /// unreadable file as a usage error; the command only asks. Throws
  /// FormatException for bad input.
  final Future<Map<String, Object?>> Function(
      Future<String> Function() readStdin,
      {Future<String> Function(String path)? readFile}) prepare;

  /// Exit codes for a failed result, keyed by [SessionResult.reason]: the
  /// operation names why it failed, the command says what that is worth.
  /// A reason not named here, and a failure with no reason, exit 1.
  /// Completed, cancelled and rejected requests keep the CLI's own codes.
  final Map<String, int> exitCodes;
}
