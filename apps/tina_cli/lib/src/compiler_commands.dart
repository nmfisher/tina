/// The `tina compiler` subcommands: the explicit form of the compiler
/// add-on's consented install. The Dart-to-wasm compiler plugins are built
/// with ships as a separate, downloadable library
/// (`libtina_dart_compiler`: dart2wasm on the Dart AOT runtime), absent
/// from a default install; the host downloads it on consent the first time
/// a plugin build needs it. `tina compiler install` runs that same flow
/// now, through the host binary — the host is what bakes in the release
/// URL and the sha256 the download is verified against, and the host is
/// what would load the library, so the decision stays in one place.
///
/// Routed from runCli before the main flag schema (the channel-subcommand
/// pattern).
library;

import 'dart:io';

const _usage = 'usage: tina compiler <install|help>\n'
    '  tina compiler install [--engine-host PATH]   download + verify the\n'
    '                                                 Dart compiler add-on\n'
    'The host binary is TINA_WASM_HOST, else `tina-wasm-host` on PATH.';

/// Routes a `tina compiler ...` invocation. Returns null when [args] is
/// not a compiler subcommand (the caller falls through to the main CLI).
Future<int?> runCompilerSubcommand(
  List<String> args, {
  String? hostOverride,
  Map<String, String>? environment,
}) async {
  if (args.isEmpty || args.first != 'compiler') return null;
  final rest = args.skip(1).toList();
  final command = rest.isEmpty ? 'help' : rest.first;
  if (command == 'help' || command == '--help' || command == '-h') {
    stdout.writeln(_usage);
    return 0;
  }
  if (command != 'install') {
    stderr.writeln('tina compiler: unknown subcommand "$command"');
    stderr.writeln(_usage);
    return 2;
  }
  var host = hostOverride;
  for (var i = 1; i < rest.length; i++) {
    final arg = rest[i];
    if (arg == '--engine-host' && i + 1 < rest.length) {
      host = rest[++i];
    } else if (arg.startsWith('--engine-host=')) {
      host = arg.substring('--engine-host='.length);
    } else {
      stderr.writeln('tina compiler install: unknown argument "$arg"');
      stderr.writeln(_usage);
      return 2;
    }
  }
  final env = environment ?? Platform.environment;
  host ??= env['TINA_WASM_HOST']?.isNotEmpty == true
      ? env['TINA_WASM_HOST']!
      : 'tina-wasm-host';
  if (host != 'tina-wasm-host' && !File(host).existsSync()) {
    stderr.writeln('tina compiler: engine host not found: $host');
    return 1;
  }
  // The host does the work: it bakes in the add-on's URL, size and
  // sha256, verifies the download before anything is decompressed or
  // loaded, and writes the library beside itself (or ~/.tina/lib).
  final process = await Process.start(
    host,
    ['--install-compiler'],
    environment: env,
    mode: ProcessStartMode.inheritStdio,
  );
  return await process.exitCode;
}
