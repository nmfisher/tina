import 'package:tina_settings/tina_settings.dart';

final commandWorkingDirectorySetting = SettingDefinition<String>(
  id: 'tina/tools/command_working_directory',
  label: 'Command working directory',
  description: 'Default directory for exec and bash calls. Blank uses the '
      'workspace; relative paths start there. A call can override this with '
      'working_directory. Changes apply to the next command.',
  defaultValue: '',
  kind: SettingKind.text,
  applyAt: ApplyAt.nextRequest,
  validate: (value) {
    if (value.contains('\u0000'))
      throw const FormatException('Invalid directory');
  },
);

final commandPathSetting = SettingDefinition<String>(
  id: 'tina/tools/command_path',
  label: 'Command PATH',
  description: 'Executable search directories separated by colons. Blank uses '
      'the built-in toolchain PATH, including /opt/homebrew/bin. Applies to '
      'both exec and bash without an export prelude. Changing PATH requires '
      'fresh command-prefix approvals.',
  defaultValue: '',
  kind: SettingKind.text,
  applyAt: ApplyAt.nextRequest,
  validate: (value) {
    if (value.contains('\u0000') ||
        value.isNotEmpty &&
            value.split(':').any((part) => !part.startsWith('/'))) {
      throw const FormatException('PATH entries must be absolute directories');
    }
  },
);

final commandEnvironmentSetting = SettingDefinition<Map<String, String>>(
  id: 'tina/tools/command_environment',
  label: 'Command environment variables',
  description: 'Explicit environment variables shared by this conversation’s '
      'commands, as a JSON object of string values. No variables are learned '
      'from shell exports. HOME, temporary directories, PATH and shell loader '
      'variables are managed separately. Changes require fresh prefix approvals.',
  defaultValue: const {},
  kind: SettingKind.object,
  secret: true,
  scopes: {SettingScope.session, SettingScope.global},
  scopeReason: 'Environment variables may contain credentials; repository '
      'settings cannot supply them.',
  applyAt: ApplyAt.nextRequest,
  decode: (value) {
    if (value is! Map ||
        value.keys.any((k) => k is! String) ||
        value.values.any((v) => v is! String)) {
      throw const FormatException('Use an object of string values');
    }
    return Map<String, String>.unmodifiable(value.cast<String, String>());
  },
  validate: (values) {
    for (final entry in values.entries) {
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(entry.key) ||
          entry.value.contains('\u0000') ||
          {
            'HOME',
            'TMPDIR',
            'TMP',
            'TEMP',
            'PATH',
            'ENV',
            'BASH_ENV',
            'SHELLOPTS',
            'BASHOPTS'
          }.contains(entry.key) ||
          entry.key.startsWith('LD_') ||
          entry.key.startsWith('DYLD_')) {
        throw FormatException(
            'Invalid or managed environment variable: ${entry.key}');
      }
    }
  },
);

/// Whether the bash tool runs its script under bash's pipefail mode when
/// bash is available, so a pipeline reports its FAILING stage's exit code
/// instead of its last command's (`false | true` is 1, not 0). The one
/// demotion: a producer cut short by its consumer (`yes | head`) ends by
/// SIGPIPE (141) while every stage to its right exited 0 — that is the
/// command succeeding, reported with a note, not as a failure. Off keeps
/// `/bin/sh -c` as before. Either way the approval economy reads the
/// same script (`shell_request.dart`): saved approvals keep matching.
final pipelineExitCodesSetting = SettingDefinition<bool>(
  id: 'tina/tools/pipeline_exit_codes',
  label: 'Pipeline exit codes (pipefail)',
  description: 'Run the bash tool under bash in pipefail mode when bash is '
      'available, so a pipeline reports the exit code of its failing stage '
      'instead of its last command. A stage cut short by its consumer (such '
      'as `| head`) is a note, not a failure. Off runs /bin/sh as before.',
  defaultValue: true,
  kind: SettingKind.toggle,
  applyAt: ApplyAt.nextRequest,
);

/// Text budget for all tool results at the transcript boundary. A tool with
/// an explicit per-call output limit may request a different bounded page.
final toolResultCharsSetting = SettingDefinition<int>(
  id: 'tina/tools/max_tool_result_chars',
  label: 'Default tool result size',
  description:
      'Maximum UTF-8 bytes returned to the model per tool result. Larger text is retained separately and can be paged with read_tool_output.',
  defaultValue: 24000,
  kind: SettingKind.integer,
  minimum: 1000,
  maximum: 64000,
  applyAt: ApplyAt.nextRequest,
);

final executionSettings = [
  toolResultCharsSetting,
  commandWorkingDirectorySetting,
  commandPathSetting,
  commandEnvironmentSetting,
  pipelineExitCodesSetting
];
