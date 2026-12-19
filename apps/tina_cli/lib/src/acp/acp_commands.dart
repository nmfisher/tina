/// Routing for the `tina acp` subcommand tree.
///
/// `tina acp` serves Tina as an ACP v1 agent over stdio. `tina acp client`
/// runs the TUI as an ACP client/editor driving another agent.
library;

import 'dart:io';

import 'acp_agent.dart';
import 'acp_client.dart';

const acpAgentUsage = '''
usage: tina acp [options]

Runs Tina as an ACP v1/v2 agent over stdio. An editor launches this command
and talks newline-delimited JSON-RPC on stdin/stdout. Logs go to stderr.

options:
  --config FILE      global config file (default ~/.tina/config)
  --store FILE       session store override
  --model MODEL      model override for every session
  --profile NAME     model profile for every session
  --no-sandbox       disable OS confinement (permission policy still applies)
  --help             show this help
''';

/// Routes `tina acp ...`; returns null for any other command.
Future<int?> runAcpSubcommand(
  List<String> args, {
  required String version,
}) async {
  if (args.isEmpty || args.first != 'acp') return null;
  if (args.length >= 2 && args[1] == 'client') {
    return runAcpClientSubcommand(args, version: version);
  }
  String? configPath;
  String? storePath;
  String? model;
  String? profile;
  var osSandbox = true;
  for (var i = 1; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--help' || arg == '-h') {
      stdout.writeln(acpAgentUsage);
      return 0;
    }
    String? take(String option) {
      if (arg == option) {
        if (++i >= args.length) return null;
        return args[i];
      }
      if (arg.startsWith('$option=')) return arg.substring(option.length + 1);
      return null;
    }

    if (arg == '--config' || arg.startsWith('--config=')) {
      final value = take('--config');
      if (value == null) {
        stderr.writeln('tina acp: --config needs a file');
        return 64;
      }
      configPath = value;
    } else if (arg == '--store' || arg.startsWith('--store=')) {
      final value = take('--store');
      if (value == null) {
        stderr.writeln('tina acp: --store needs a file');
        return 64;
      }
      storePath = value;
    } else if (arg == '--model' || arg.startsWith('--model=')) {
      final value = take('--model');
      if (value == null) {
        stderr.writeln('tina acp: --model needs a value');
        return 64;
      }
      model = value;
    } else if (arg == '--profile' || arg.startsWith('--profile=')) {
      final value = take('--profile');
      if (value == null) {
        stderr.writeln('tina acp: --profile needs a value');
        return 64;
      }
      profile = value;
    } else if (arg == '--no-sandbox') {
      osSandbox = false;
    } else {
      stderr.writeln('tina acp: unknown argument $arg');
      stderr.writeln(acpAgentUsage);
      return 64;
    }
  }
  return runAcpAgent(
    options: AcpAgentOptions(
      configPath: configPath,
      storePath: storePath,
      model: model,
      profile: profile,
      osSandbox: osSandbox,
      version: version,
    ),
  );
}
