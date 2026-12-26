import 'dart:io';

import 'package:tina_core/tina_core.dart';
import 'tool_descriptions.dart';

import 'process_runner.dart';
import 'process_tool_base.dart';
import 'shell_request.dart';
import 'tool_input.dart';

/// `bash` — run a **command string** in a shell.
///
/// The tool's own signature says what it is: the model writes one string and
/// the shell interprets all of it, so the command can do anything the
/// process can do. Argument checking cannot make that safe and this tool
/// does not pretend to try — the *runner* it is handed decides per call
/// whether the command runs. Read-only scripts use enforced confinement;
/// writable scripts follow the shared mode policy.
/// That is also why this is not `exec` with a string mode bolted
/// on: the two shapes are kept apart, here and in [ExecTool].
class BashTool extends ProcessToolBase {
  /// The runner this tool starts processes through. Enforcement lives on
  /// the runner; the tool carries no policy of its own.
  @override
  final ProcessRunner runner;

  /// The directory the command runs in. Null means the process inherits the
  /// host's cwd.
  final String? workingDirectory;
  final String? Function()? readWorkingDirectory;

  /// The shell that interprets the command string, with the flag that hands
  /// it the script. Defaults to `/bin/sh -c` on POSIX.
  final String shell;
  final String shellFlag;

  /// Extra environment for the child, on top of the inherited environment.
  final Map<String, String>? environment;

  /// Whether to run the script under bash's pipefail mode (the
  /// `tina/tools/pipeline_exit_codes` setting; the tools plugin wires it).
  /// Only a `sh` or `bash` [shell] can take it: the request becomes
  /// `<bash> -o pipefail -c <script>` when bash is available
  /// ([bashAvailable]), and stays [shell] [shellFlag] otherwise — a
  /// container without bash keeps today's `/bin/sh -c`. The script the
  /// approval economy reads is the same in both forms
  /// ([shellScriptOf]); what changes is the exit code a pipeline
  /// reports: its failing stage's, not its last command's. Off at the
  /// class level; the plugin turns it on from the setting, read at each
  /// call ([readPipefail]; a fixed [pipefail] when none is given).
  final bool Function() readPipefail;

  /// Whether `/bin/bash` can be executed here. Injectable; the default
  /// checks the file's executable bits once per call.
  final bool Function() bashAvailable;

  BashTool({
    required this.runner,
    this.workingDirectory,
    this.readWorkingDirectory,
    this.shell = '/bin/sh',
    this.shellFlag = '-c',
    this.environment,
    bool pipefail = false,
    bool Function()? readPipefail,
    bool Function()? bashAvailable,
  })  : readPipefail = readPipefail ?? (() => pipefail),
        bashAvailable = bashAvailable ?? _defaultBashAvailable;

  static bool _defaultBashAvailable() => isExecutableFile('/bin/bash');

  bool get _canPipefail {
    final basename = shell.split('/').last;
    return readPipefail() && (basename == 'sh' || basename == 'bash') &&
        bashAvailable();
  }

  /// The shell and arguments this call runs with: the pipefail form
  /// under bash when it is on and bash is there, else the configured
  /// form. Bash checks the actual final pipeline before returning.
  ({String command, List<String> arguments}) resolve(String command) {
    final basename = shell.split('/').last;
    if (!_canPipefail) {
      return (command: shell, arguments: [shellFlag, command]);
    }
    return (
      command: basename == 'bash' ? shell : '/bin/bash',
      arguments: shellArgumentsFor(
          command.contains('|') ? '$pipelineExitTrap$command$pipelineStatusCheck' : command,
          pipefail: true),
    );
  }

  @override
  Duration get defaultTimeout => const Duration(minutes: 10);

  /// What the model is told about pipelines, by mode.
  String get _pipelineNote => _canPipefail
      ? 'Pipelines report their failing stage\'s exit code (pipefail); a '
          'stage cut short by its consumer, such as `| head`, is a note, '
          'not a failure. '
      : 'In a pipeline the exit code is the last command\'s. ';

  @override
  ToolSchema get schema => ToolSchema(
        describe: describeBash,
        name: 'bash',
        description:
            'Run a shell command string and capture its exit code, stdout and '
            'stderr. The string is interpreted whole by the shell — pipes, '
            'expansions and redirects all apply — so it can do anything the '
            'process can. Prefer `exec` when you have a program and literal '
            'arguments. '
            '$_pipelineNote'
            'Each call is checked against the session\'s '
            'permissions before anything runs; a refusal arrives as this '
            'call\'s error result. New user input makes a running command yield '
            'a job ID without stopping it. Set background true for long-running work '
            'to return a job ID as soon as it starts; use process to inspect, wait or cancel. '
            'Approval economy: when a command form was already approved this '
            'session, rerun the SAME form (same executable and leading '
            'arguments) instead of a new variation — changed syntax needs '
            'fresh approval and interrupts the work.',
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
                      'field over cd some_dir && command.',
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
            'command': {
              'type': 'string',
              'description': 'The shell command string to run.',
            },
            'timeout': {
              'type': 'integer',
              'description': 'Seconds to wait before the command is killed. '
                  'Default 600.',
            },
          },
          'required': ['command'],
        },
      );

  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    final String command;
    final String? directory;
    try {
      validateProcessFields(input, schema.inputSchema);
      directory = processWorkingDirectory(
          input, readWorkingDirectory?.call() ?? workingDirectory);
      command = requiredString(input, 'command');
    } on ToolValidationException catch (e) {
      return ToolResult.error(e.message);
    }
    final resolved = resolve(command);
    return runRequest((
      command: resolved.command,
      arguments: resolved.arguments,
      workingDirectory: directory,
      environment: environment,
      stdin: null,
      timeout: timeoutFrom(input) ?? defaultTimeout,
    ), control: control, input: input);
  }
}

/// Whether [path] is an executable file (POSIX mode bits; false on
/// platforms without them). One stat, no spawn.
bool isExecutableFile(String path) {
  try {
    final mode = File(path).statSync().mode;
    return mode != 0 && (mode & 0x49) != 0;
  } on FileSystemException {
    return false;
  }
}
