/// The Tina command-line application: argument routing and process startup.
library;

export 'src/cli.dart';
export 'src/process_launcher.dart' show initializeProcessLauncher;
export 'src/orphan_reaper.dart' show becomeChildSubreaper, isChildSubreaper, startOrphanReaper;
export 'src/shell_completion.dart';
