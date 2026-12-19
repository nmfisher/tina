import 'package:path/path.dart' as p;

import 'process_runner.dart';

/// The shells whose `-c` form tina treats as "a shell string": the
/// request's script is exposed to the approval economy as text, never
/// as opaque argv.
const _shells = {'sh', 'bash', 'zsh', 'dash', 'ksh'};

/// The option pair the bash tool adds for pipeline exit codes
/// (`bash -o pipefail -c <script>`): the one non-`-c` prefix a shell
/// request may carry.
const pipefailOptions = ['-o', 'pipefail'];

/// Bash alone knows the stage statuses. Capture them in the first
/// expansion after the script. A final failure, an explicit exit, or
/// any non-SIGPIPE failure keeps its original status. Scope the
/// positional arguments to a subshell so EXIT traps retain their own.
const pipelineStatusCheck = r'''

(
  set -- "$?" "${PIPESTATUS[@]}"
  if [[ $1 == 141 && $# -gt 2 && ${!#} == 0 ]]; then
    for stage in "${@:2}"; do
      [[ $stage == 0 || $stage == 141 ]] || exit "$1"
    done
    printf '%s\n' 'note: pipeline producer returned SIGPIPE (141), final stage succeeded.' >&2
    exit 0
  fi
  exit "$1"
)''';

/// The script a shell-string request carries — `<shell> -c <script>` or
/// `<shell> -o pipefail -c <script>` — or null when the request is not
/// one (an exec request, a shell with other options, a shell invoked on
/// a file). Both forms mean the same thing to every reader: the same
/// script, the same approval text. A shell the bash tool picks for its
/// exit-code semantics never changes what is approved, remembered or
/// described.
String? shellScriptOf(ProcessRequest request) {
  if (!_shells.contains(p.basename(request.command))) return null;
  final arguments = request.arguments;
  if (arguments.length == 2 && arguments.first == '-c') return arguments[1];
  if (arguments.length == 4 &&
      arguments[0] == pipefailOptions[0] &&
      arguments[1] == pipefailOptions[1] &&
      arguments[2] == '-c') {
    final script = arguments[3];
    return script.endsWith(pipelineStatusCheck)
        ? script.substring(0, script.length - pipelineStatusCheck.length)
        : script;
  }
  return null;
}

/// Whether [request] is a shell string.
bool isShellString(ProcessRequest request) => shellScriptOf(request) != null;

/// The request's shell, script and whether it asked for pipefail, in one
/// read — for callers that need all three.
({String shell, String script, bool pipefail}) shellStringOf(
        ProcessRequest request) =>
    (
      shell: request.command,
      script: shellScriptOf(request)!,
      pipefail: request.arguments.length == 4,
    );

/// The request form for [script] under [shell]: `<shell> -c <script>`,
/// or `<shell> -o pipefail -c <script>` when [pipefail].
List<String> shellArgumentsFor(String script, {required bool pipefail}) => [
      if (pipefail) ...pipefailOptions,
      '-c',
      script,
    ];
