import 'package:tina_host/tina_host.dart';
import 'plugin_catalog.dart';
import 'cli_schema.dart';

// These options select application resources or a startup operation. Feature
// options are declared by their plugins and collected from the catalog below.
const configOption = CliOption(
  'config',
  description: 'Global configuration file.',
  valueName: 'FILE',
  completion: CliCompletion.file,
);
const cwdOption = CliOption(
  'cwd',
  description: 'Workspace directory.',
  valueName: 'DIR',
  completion: CliCompletion.directory,
);
const storeOption = CliOption(
  'store',
  description: 'Session store (default: workspace store).',
  valueName: 'FILE',
  completion: CliCompletion.file,
);
const resumeOption = CliOption(
  'resume',
  description:
      'Resume an ID, or select a saved session with Up/Down, Enter and Escape.',
  value: CliValue.optional,
  valueName: 'ID',
);
const continueOption = CliOption(
  'continue',
  description:
      'Reopen the most recently updated main session in the workspace store.',
  value: CliValue.none,
  abbreviation: 'c',
);
const configureOption = CliOption(
  'configure',
  description: 'Edit global provider, model, plugin and request settings.',
  value: CliValue.none,
);
const versionOption = CliOption(
  'version',
  description: 'Print the version.',
  value: CliValue.none,
  abbreviation: 'v',
);
const helpOption = CliOption(
  'help',
  description: 'Show usage.',
  value: CliValue.none,
  abbreviation: 'h',
);
const completionOption = CliOption(
  'completion',
  description: 'Print an offline shell completion script.',
  valueName: 'SHELL',
  choices: ['bash', 'zsh', 'fish'],
);
const backendOption = CliOption(
  'backend',
  description:
      'Terminal renderer: auto uses notcurses, falling back to ANSI; inside tmux auto uses ANSI.',
  valueName: 'BACKEND',
  choices: ['auto', 'ansi', 'notcurses'],
);
const importSessionsOption = CliOption(
  'import-sessions',
  description:
      'Import a legacy session root, directory, manifest or JSONL file into the session store; print IDs for --resume. Sources stay unchanged.',
  valueName: 'PATH',
  completion: CliCompletion.file,
);
const dryRunOption = CliOption(
  'dry-run',
  description: 'Preview --import-sessions without writing.',
  value: CliValue.none,
);
const onExitOption = CliOption(
  'on-exit',
  description:
      'Run COMMAND through /bin/sh when a headless command run exits, with '
      'TINA_EXIT_CODE, TINA_SESSION, TINA_REASON and TINA_STATUS in its '
      'environment. Waited on for at most 5 s; its output goes to stderr, and '
      'a hook still running then must redirect its output and detach '
      '(cmd >/dev/null 2>&1 &) or its next write kills it. '
      'Requires a session command such as --goal. Runs for every submitted '
      'run, including one that dies on an error; a usage error or a failed '
      'prepare starts no run and runs no hook.',
  valueName: 'COMMAND',
);
const yoloOption = CliOption(
  'yolo',
  description:
      'Authorize requested capabilities for this launch without permission review or a safety judge. '
      'Explicit Yes/No confirmations and configured OS confinement still apply. '
      'Use with --no-sandbox to also lift filesystem and network confinement.',
  value: CliValue.none,
);
const pipesOption = CliOption(
  'pipes',
  description:
      'Run headless over stdio: line-delimited JSON requests on stdin, '
      'line-delimited JSON events on stdout. Not combinable with session '
      'commands, --configure, --import-sessions, --models, --resume or --continue.',
  value: CliValue.none,
);
const engineOption = CliOption(
  'engine',
  description:
      'Session engine: native (in-process; default), wasm (spawn '
      'tina-wasm-host), or a path to any command speaking the pipes protocol '
      'on stdio. Interactive only; the model comes from the config file.',
  valueName: 'ENGINE',
);
const engineHostOption = CliOption(
  'engine-host',
  description:
      'Engine binary for --engine wasm (default: TINA_WASM_HOST, then '
      'tina-wasm-host on PATH).',
  valueName: 'PATH',
  completion: CliCompletion.file,
);
const engineArgOption = CliOption(
  'engine-arg',
  description:
      'Extra arguments for the spawned engine, whitespace-separated (for '
      'example: --engine-arg "--plugin-component=p.wasm --plugin-watch").',
  valueName: 'ARGS',
);

CliSchema applicationCliSchema({
  PluginRegistry<SessionPluginContext>? registry,
}) {
  registry ??= firstPartyPlugins();
  return CliSchema(
    bootstrap: const [
      configOption,
      cwdOption,
      storeOption,
      resumeOption,
      continueOption,
      configureOption,
      versionOption,
      helpOption,
      completionOption,
      backendOption,
      importSessionsOption,
      dryRunOption,
      onExitOption,
      yoloOption,
      pipesOption,
      engineOption,
      engineHostOption,
      engineArgOption,
    ],
    plugins: {
      for (final id in registry.ids)
        if (registry.definition(id).cli case final cli?) id: cli,
    },
  );
}
