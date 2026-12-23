import 'package:tina_core/tina_core.dart';
import 'tool_descriptions.dart';

import 'process_runner.dart';
import 'process_tool_base.dart';
import 'tool_input.dart';

/// `exec` — run a program with literal arguments, no shell.
///
/// Arguments are passed unchanged to the selected program. No shell quoting,
/// expansion or implicit option separator is applied. Permission and OS
/// sandbox enforcement still wrap every invocation.
class ExecTool extends ProcessToolBase {
  /// The runner this tool starts processes through. Enforcement lives on
  /// the runner; the tool carries no policy of its own.
  @override
  final ProcessRunner runner;

  /// The directory the program runs in. Null means the process inherits the
  /// host's cwd.
  final String? workingDirectory;
  final String? Function()? readWorkingDirectory;

  /// Extra environment for the child, on top of the inherited environment.
  final Map<String, String>? environment;

  ExecTool({
    required this.runner,
    this.workingDirectory,
    this.readWorkingDirectory,
    this.environment,
  });

  @override
  Duration get defaultTimeout => const Duration(minutes: 10);

  @override
  ToolSchema get schema => const ToolSchema(
        describe: describeExec,
        name: 'exec',
        description:
            'Run a program directly with literal arguments, without a shell. '
            'Captures stdout, stderr and the exit code. Shell expansions, '
            'pipes and redirects are not interpreted. Arguments are passed '
            'unchanged, including options and subcommands; no -- is inserted. '
            'Include an option separator yourself only where the program '
            'supports and needs it. Prefer `bash` for anything needing shell '
            'syntax. Each call is checked against the session\'s permissions '
            'before anything runs; a refusal arrives as this call\'s error '
            'result. New user input makes a running command yield a job ID '
            'without stopping it. Set background true for long-running work '
            'to return a job ID as soon as it starts; use process to inspect, wait or cancel.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'access': {
              'type': 'string',
              'enum': ['read-only', 'workspace-write'],
              'description':
                  'Execution profile. Sandboxed commands default to read-only in ask, auto and read-only modes, so workspace inspection never asks for execution approval, including arbitrary scripts and Git options. Request workspace-write explicitly for commands that create, modify, rename or delete files. Unrecognized commands also select a writable profile when write_directories is declared. Recognized readers default to read-only in other modes. Outside paths and network are reviewed according to the active permission mode.'
            },
            'read_directories': {
              'type': 'array',
              'items': {'type': 'string'},
              'maxItems': 32,
              'description':
                  'Additional existing directories to read for this invocation. Relative paths resolve from working_directory. Reviewed with the command according to the active permission mode; keeps the sandbox active and does not save a grant. Prefer this over outside_sandbox for external files or toolchains.'
            },
            'write_directories': {
              'type': 'array',
              'items': {'type': 'string'},
              'maxItems': 32,
              'description':
                  'Additional existing directories to read and write for this invocation and its children. Includes creation, deletion and renaming. Reviewed with the command; network and protected-path restrictions remain. Use the narrowest existing parent.'
            },
            'env': {
              'type': 'object',
              'additionalProperties': {'type': 'string'},
              'description':
                  'Per-call environment overrides, e.g. PUB_CACHE. HOME, PATH and loader variables are managed by tina.',
            },
            'max_output_chars': {
              'type': 'integer',
              'minimum': 1000,
              'maximum': 64000,
              'description':
                  'Maximum returned output characters (default 24000). Larger output can be inspected by reference using process.',
            },
            'working_directory': {
              'type': 'string',
              'description':
                  'Directory for this invocation. Relative paths resolve from '
                      'the session working directory. Defaults to the session '
                      'directory; does not affect later calls. Prefer this '
                      'field over a shell cd command.',
            },
            'outside_sandbox': {
              'type': 'boolean',
              'description':
                  'Request running this exact command outside the OS sandbox. '
                      'Request this immediately when host credentials/configuration are needed; no failed attempt is required. Reviewed by the auto-approver in auto mode and by the user in approve mode. Uses real HOME and grants host filesystem and network '
                      'access to this subprocess tree only. Default false.',
            },
            'sandbox_reason': {
              'type': 'string',
              'description':
                  'Required when outside_sandbox is true. Explain why this '
                      'command needs access unavailable inside the sandbox.',
            },
            'background': {
              'type': 'boolean',
              'description':
                  'Return a job ID after approval and startup; keep the process running while handling other work. Default false. Jobs stop when this session exits. The timeout still applies.',
            },
            'network': {
              'type': 'boolean',
              'description':
                  'Request network access for this subprocess and its children. Requires explicit human approval or a matching human grant; filesystem confinement is unchanged.'
            },
            'network_reason': {
              'type': 'string',
              'description':
                  'Required when network is true. Explain why network access is needed.'
            },
            'program': {
              'type': 'string',
              'description': 'Program to run (looked up on PATH).',
            },
            'args': {
              'type': 'array',
              'items': {'type': 'string'},
              'description':
                  'Argument list passed unchanged to the program, including '
                      'options and subcommands. No shell interpretation.',
            },
            'timeout': {
              'type': 'integer',
              'description':
                  'Seconds to wait before the program is killed. Default 600.',
            },
          },
          'required': ['program'],
        },
      );

  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    final String program;
    final List<String> modelArgs;
    final String? directory;
    try {
      validateProcessFields(input, schema.inputSchema);
      directory = processWorkingDirectory(
          input, readWorkingDirectory?.call() ?? workingDirectory);
      program = requiredString(input, 'program');
      final raw = input['args'];
      if (raw == null) {
        modelArgs = const [];
      } else {
        if (raw is! List || raw.any((e) => e is! String)) {
          return ToolResult.error('args must be a list of strings');
        }
        modelArgs = List<String>.from(raw);
      }
    } on ToolValidationException catch (e) {
      return ToolResult.error(e.message);
    }

    return runRequest((
      command: program,
      arguments: modelArgs,
      workingDirectory: directory,
      environment: environment,
      stdin: null,
      timeout: timeoutFrom(input) ?? defaultTimeout,
    ), control: control, input: input);
  }
}
