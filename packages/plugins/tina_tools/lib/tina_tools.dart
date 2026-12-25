/// tina_tools — the basic file tools (ls, read, write, edit, glob, stat) over
/// a [FileSystem] seam, with the sandbox that confines them to a workspace
/// root and away from `~/.tina`. Value types come from tina_core; each tool
/// declares its own capabilities. Mounting these onto a loop is the host's
/// job: this package does not depend on any terminal.
library;

export 'src/process_tree.dart' show killProcessTree;
export 'src/captured_process.dart';

export 'package:tina_core/tina_core.dart'
    show ToolResult, ToolSchema, ToolDescription;

export 'src/atomic_write.dart';
export 'src/capability_envelope.dart';
export 'src/scopes_store.dart';
export 'src/bash_tool.dart';
export 'src/binary_kind.dart';
export 'src/edit_tool.dart';
export 'src/exec_tool.dart';
export 'src/execution_settings.dart';
export 'src/command_prefix.dart';
export 'src/command_exact.dart';
export 'src/fenced_arguments.dart';
export 'src/file_system.dart';
export 'src/glob.dart';
export 'src/glob_tool.dart';
export 'src/io_file_system.dart';
export 'src/ls_tool.dart';
export 'src/memory_file_system.dart';
export 'package:tina_mode/tina_mode.dart';
export 'src/os_sandbox_runner.dart';
export 'src/permissions.dart';
export 'src/process_runner.dart';
export 'src/process_jobs.dart';
export 'src/process_tool_base.dart';
export 'src/read_tool.dart';
export 'src/read_only_commands.dart' show literalShellParts, ShellCommandPart;
export 'src/read_many_tool.dart';
export 'src/inspection_tools.dart';
export 'src/read_directories.dart';
export 'src/write_directories.dart';
export 'src/sandbox_failure.dart';
export 'src/sandbox_layout.dart';
export 'src/shell_request.dart';
export 'src/sandbox_home.dart';
export 'src/scratch_notice.dart';
export 'src/sandboxed_file_system.dart';
export 'src/sandboxed_process_runner.dart';
export 'src/speculative_cache.dart';
export 'src/stat_tool.dart';
export 'src/tool.dart';
export 'src/tool_file_system.dart';
export 'src/tool_input.dart';
export 'src/tool_descriptions.dart';
export 'src/write_tool.dart';

export 'src/tools_plugin.dart';
export 'src/tools_plugin_surface.dart';
export 'src/cli.dart';

export 'src/approval_plugin.dart';
export 'src/command_approval_store.dart';

export 'src/path_grants.dart';

export 'src/resource_approval_store.dart';
