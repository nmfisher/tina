import 'dart:io';
import 'dart:async';
import 'package:tina_host/tina_host.dart';
import 'package:tina_providers/tina_providers.dart';
import 'package:tina_tools/tina_tools.dart' show noSandboxOption;
import 'cli_options.dart';
import 'channel_commands.dart';
import 'memory_commands.dart';
import 'engine_launcher.dart';
import 'pipes.dart';
import 'acp/acp_commands.dart';
import 'plugin_catalog.dart';
import 'compiler_commands.dart';
import 'plugin_commands.dart';
import 'package:tina_persistence/tina_persistence.dart';
import 'package:tina_tui/tina_tui.dart';
import 'package:tina/tui.dart';
import 'shell_completion.dart';
import 'restart.dart';
import 'run_status.dart';
import 'run_status_view.dart';
import 'session_selection.dart';
import 'tui_remote.dart';
import 'workspace_gitignore.dart';

String get cliHelp => applicationCliSchema().help;

/// What a startup or internal failure exits with (the CLI's EX_NOINPUT).
/// The handler that reports the error and the status a run's failure path
/// records must agree on it, so they share this constant.
const int internalExitCode = 66;

/// A session command's `@FILE` source, read whole before the session
/// exists. Unreadable is a usage error carrying the OS's reason, so the
/// command that asked never has to touch the process.
Future<String> _readTextFile(String path) async {
  try {
    return await File(path).readAsString();
  } on FileSystemException catch (e) {
    throw FormatException(
        'cannot read $path (${e.osError?.message ?? e.message})');
  }
}

Future<int> runCli(
  List<String> args, {
  String version = '0.0.0',
  AssemblyDiagnostics? diagnostics,
  void Function(PluginRegistry<SessionPluginContext>)? registerPlugins,
  Future<String> Function()? readStdin,
  String? Function() locateTerminalDevice = terminalDevicePath,
  Map<String, String> environment = const {},
}) async {
  final env = environment.isEmpty ? Platform.environment : environment;
  // The `tina plugin` subcommand tree routes before the main flag schema:
  // its arguments are a different grammar (design doc section 6).
  final globalTinaDir = env['HOME'] != null
      ? '${env['HOME']}/.tina'
      : Directory.current.path;
  final pluginExit = await runPluginSubcommand(
    args,
    globalConfigPath: '$globalTinaDir/config',
  );
  if (pluginExit != null) {
    return pluginExit;
  }
  final acpExit = await runAcpSubcommand(args, version: version);
  if (acpExit != null) {
    return acpExit;
  }
  final channelExit = await runChannelSubcommand(args);
  if (channelExit != null) {
    return channelExit;
  }
  final memoryExit = await runMemorySubcommand(args, environment: env);
  if (memoryExit != null) {
    return memoryExit;
  }
  final compilerExit = await runCompilerSubcommand(args, environment: env);
  if (compilerExit != null) {
    return compilerExit;
  }
  final registry = firstPartyPlugins();
  registerPlugins?.call(registry);
  final schema = applicationCliSchema(registry: registry);
  final CliArguments parsed;
  final ({String owner, CliSessionCommand command})? selected;
  try {
    parsed = schema.parse(args);
    if (parsed.contains(versionOption)) {
      stdout.writeln('tina $version (engine2)');
      return 0;
    }
    if (parsed[completionOption] case final shell?) {
      stdout.writeln(shellCompletion(shell, schema: schema));
      return 0;
    }
    if (parsed.contains(helpOption)) {
      stdout.writeln(schema.help);
      return 0;
    }
    schema.validate(parsed);
    selected = schema.sessionCommand(parsed);
    if (parsed.contains(onExitOption) && selected == null) {
      throw const FormatException(
          '--on-exit requires a session command such as --goal');
    }
  } on FormatException catch (e) {
    // One line, not the whole help: the reason a harness acts on and a
    // pointer for a human. A headless invocation gets it on stdout too,
    // the stream a harness is more likely to keep.
    final line = 'tina: ${e.message} (see --help)';
    stderr.writeln(line);
    // --pipes stdout is the JSON protocol, one object per line that the
    // launcher parses: a usage error there stays on stderr. A plain
    // headless run's stdout is where a harness reads, so it gets a copy.
    if (!pipesOption.spellings.any(args.contains) &&
        schema.headlessInvocation(args)) {
      stdout.writeln(line);
    }
    return 64;
  }
  final configPath = parsed[configOption];
  final model = parsed[modelOption];
  final profile = parsed[profileOption];
  final backend = parsed[backendOption] ?? 'auto';
  final osSandbox = !parsed.contains(noSandboxOption);
  final yolo = parsed.contains(yoloOption);
  final listProvider = parsed[modelsOption];
  final listModels = parsed.contains(modelsOption);
  final storePath = parsed[storeOption];
  var sessionId = parsed[resumeOption];
  final resume = parsed.contains(resumeOption);
  final continueLatest = parsed.contains(continueOption);
  final configure = parsed.contains(configureOption);
  final legacySource = parsed[importSessionsOption];
  final dryRun = parsed.contains(dryRunOption);
  final workingDirectory = parsed[cwdOption] ?? Directory.current.path;
  final command = selected?.command;
  final pipes = parsed.contains(pipesOption);
  final headless = command != null || pipes;
  final engineSpec = parsed[engineOption];
  final remoteEngine = engineSpec != null && engineSpec != 'native';
  if (remoteEngine) {
    final conflicts = [
      if (pipes) '--pipes',
      if (command != null) command.option.flag,
      if (configure) '--configure',
      if (legacySource != null) '--import-sessions',
      if (listModels) '--models',
      if (dryRun) '--dry-run',
      if (model != null) '--model',
      if (profile != null) '--profile',
    ];
    if (conflicts.isNotEmpty) {
      stderr.writeln(
        'tina: --engine cannot be combined with ${conflicts.join(', ')}',
      );
      return 64;
    }
  }
  if (!Directory(workingDirectory).existsSync()) {
    stderr.writeln('tina: workspace does not exist: $workingDirectory');
    return internalExitCode;
  }
  if (pipes) {
    final conflicting = [
      if (command != null) command.option.flag,
      if (configure) '--configure',
      if (legacySource != null) '--import-sessions',
      if (listModels) '--models',
      if (resume) '--resume',
      if (continueLatest) '--continue',
    ];
    if (conflicting.isNotEmpty) {
      stderr.writeln(
        'tina: --pipes cannot be combined with ${conflicting.join(', ')}',
      );
      return 64;
    }
  }
  if (headless && (configure || legacySource != null || listModels)) {
    stderr.writeln(
      'tina: ${command == null ? '--pipes' : command.option.flag} cannot be '
      'combined with --configure, --import-sessions or --models',
    );
    return 64;
  }
  if (listModels &&
      (resume || continueLatest || configure || legacySource != null)) {
    stderr.writeln(
      'tina: --models cannot configure, import or resume a session',
    );
    return 64;
  }
  if ([
            resume,
            continueLatest,
            configure,
            legacySource != null,
          ].where((v) => v).length >
          1 ||
      (dryRun && legacySource == null)) {
    stderr.writeln(
      'tina: --continue, --resume, --configure and --import-sessions are mutually exclusive; --dry-run requires --import-sessions',
    );
    return 64;
  }

  if (legacySource != null) {
    SessionStore? store;
    try {
      if (!dryRun) {
        final path = storePath ?? defaultSessionStorePath(workingDirectory);
        File(path).parent.createSync(recursive: true);
        store = SessionStore.open(path);
      }
      final results = const LegacySessionImporter().importPath(
        legacySource,
        store: store,
      );
      for (final result in results) {
        stdout.writeln(
          '${result.status.name}: ${result.id ?? result.source}'
          '${result.active ? ' (legacy active conversation)' : ''}'
          ' — ${result.messages} source messages',
        );
        if (result.error != null) stderr.writeln('  ${result.error}');
        for (final warning in result.warnings) {
          stdout.writeln('  $warning');
        }
      }
      stdout.writeln(
        'Import ${dryRun ? 'preview' : 'finished'}: '
        '${results.where((r) => r.status == LegacyImportStatus.imported || r.status == LegacyImportStatus.ready).length} '
        '${dryRun ? 'ready' : 'imported'}, '
        '${results.where((r) => r.status == LegacyImportStatus.skipped).length} skipped, '
        '${results.where((r) => r.status == LegacyImportStatus.failed).length} failed.',
      );
      return results.any((r) => r.status == LegacyImportStatus.failed) ? 65 : 0;
    } catch (e) {
      stderr.writeln('tina: $e');
      return 65;
    } finally {
      store?.close();
    }
  }

  if (command?.readsStdin == true && resume && sessionId == null) {
    stderr.writeln(
      'tina: use --continue or --resume ID when reading ${command!.option.flag} from stdin',
    );
    return 64;
  }
  // Capture restart state before a startup picker, configuration editor or
  // native backend can take ownership of stdin. Missing pathname information
  // affects only automatic restart, never an otherwise usable terminal.
  final terminalDevice = !headless && stdin.hasTerminal
      ? locateTerminalDevice()
      : null;
  StartupTerminal? startup;
  final defaultStore = remoteEngine
      ? '$workingDirectory/.tina/sessions.jsonl'
      : defaultSessionStorePath(workingDirectory);
  if (continueLatest || (resume && sessionId == null)) {
    try {
      final sessions = resumableSessions(
        storePath ?? defaultStore, wasm: remoteEngine,
      );
      if (sessions.isEmpty) {
        stderr.writeln('tina: no main sessions to resume');
        return internalExitCode;
      }
      if (continueLatest) {
        sessionId = sessions.first.id;
      } else if (!headless && stdin.hasTerminal && stdout.hasTerminal) {
        startup = StartupTerminal.open(backend: backend);
        sessionId = await startup.pickSession(sessionChoices(sessions));
      } else {
        sessionId = pickSession(
          sessionChoices(sessions),
          readLine: stdin.readLineSync,
          writeLine: stdout.writeln,
        );
      }
      if (sessionId == null) {
        startup?.close();
        return 0;
      }
    } catch (e) {
      startup?.close();
      stderr.writeln('tina: $e');
      return internalExitCode;
    }
  }
  try {
    Map<String, Object?> operationArguments = const {};
    try {
      operationArguments =
          await command?.prepare.call(
            readStdin ??
                () => stdin.transform(systemEncoding.decoder).join(),
            readFile: _readTextFile,
          ) ??
          const {};
    } on FormatException catch (e) {
      // The input's problem, not the command line's: no --help hint, but
      // the same two streams for a headless run.
      final line = 'tina: ${e.message}';
      stderr.writeln(line);
      if (headless) stdout.writeln(line);
      return 64;
    }
    final path = configPath ?? defaultConfigPath();
    if (listModels) {
      final loaded = loadTinaConfig(path: path);
      if (loaded is TinaConfigProblem) throw FormatException(loaded.problem);
      for (final descriptor in loaded.config.descriptors) {
        if (listProvider != null && descriptor.id != listProvider) continue;
        for (final name in descriptor.models.keys) {
          if (!(loaded.config.providers[descriptor.id]?.disabledModels.contains(
                name,
              ) ??
              false)) {
            stdout.writeln('${descriptor.id}/$name');
          }
        }
      }
      // The config's profile presets follow the model list — authored
      // configs only, so legacy configs keep their clean model listing.
      if (listProvider == null && loaded.config.profilesTable) {
        stdout.writeln('profiles:');
        final names = loaded.config.profiles.keys.toList()..sort();
        for (final name in names) {
          final preset = loaded.config.profiles[name]!;
          final legs = [
            for (final leg in ProfileLeg.values)
              if (preset.legReference(leg,
                      sessionProvider:
                          loaded.config.providerId ?? 'anthropic')
                  case final ref?)
                '${leg.name} $ref',
          ];
          stdout.writeln(
              '${name == loaded.config.profile ? '*' : ' '} $name'
              '${legs.isEmpty ? '' : ' — ${legs.join(' · ')}'}');
        }
      }
      return 0;
    }
    if (configure || !File(path).existsSync()) {
      if (!stdin.hasTerminal || !stdout.hasTerminal) {
        stderr.writeln(
          'tina: configure a provider and model in $path, or run tina --configure in a terminal',
        );
        return 78;
      }
      final saved = await runConfigEditor(
        path,
        backend: backend,
        startup: startup,
      );
      stdout.writeln(
        saved ? 'Settings saved. Run tina to start.' : 'Settings unchanged.',
      );
      return 0;
    }

    // The TUI over a spawned engine process (Option 1 Phase B): the
    // engine speaks pipes on stdio; the renderer stays native. Everything
    // below this branch assembles the in-process native engine.
    if (remoteEngine) {
      final resolvedStore = storePath ?? defaultStore;
      final launched = await startRemoteEngine(
        spec: engineSpec,
        hostOverride: parsed[engineHostOption],
        extraArgs: parsed[engineArgOption],
        workingDirectory: workingDirectory,
        configPath: path,
        storePath: resolvedStore,
        resumeSessionId: sessionId,
        yolo: yolo,
      );
      // The cache preflight notice rides the same startup note as the
      // host's boot-timing line (see RemoteTuiSession's presentation).
      final session = await RemoteTuiSession.start(launched.engine,
          startupNote: launched.cacheNotice);
      final int result;
      try {
        result = await runTui(session, backend: backend, startup: startup);
      } finally {
        await session.shutdown();
      }
      stdout.writeln(_remoteResumeHint(
        sessionId: session.sessionId,
        store: resolvedStore,
        workingDirectory: workingDirectory,
        configPath: configPath,
        storePath: storePath,
        backend: parsed[backendOption],
        engine: engineSpec,
      ));
      return result;
    }
    // Assemble the session with a buffered terminal shared by its plugins.
    String? restartRoot;
    String? restartSession;
    final assembly = SessionAssembly.start(
      diagnostics: diagnostics,
      // Reuse the declarations that supplied parsing/help, without calling
      // extension registration a second time during assembly.
      registerPlugins: (target) {
        for (final id in registry.ids.where((id) => !id.startsWith('tina/'))) {
          target.registerDefinition(registry.definition(id));
        }
      },
      options: AssemblyOptions(
        configPath: configPath,
        version: version,
        workingDirectory: workingDirectory,
        storePath: storePath,
        sessionId: sessionId,
        model: model,
        profile: profile,
        osSandbox: osSandbox,
        yolo: yolo,
        interactive: !headless,
        approvalChannel: headless ? 'tina/approvals-stream' : null,
        onRestart: headless
            ? null
            : (root, id) {
                restartRoot = root;
                restartSession = id;
              },
      ),
    );

    if (pipes) {
      try {
        return await runSessionPipes(assembly);
      } finally {
        await assembly.shutdown();
      }
    }

    if (command != null) {
      // The run's end goes to <store>.status and to --on-exit; a previous
      // run's status must never be read as this one's.
      final statusPath = runStatusPath(
          storePath: storePath, workingDirectory: workingDirectory);
      clearRunStatus(statusPath);
      // The same file, alive: a view of the log, rewritten on change
      // (never per tick), change-gated and atomic, so a loop can tell
      // from it alone whether the run lives, what it last did, and
      // whether a steer is waiting. At exit the record below lands in it.
      final statusFile = RunStatusFile(statusPath,
          onWriteFailure: (message) => stderr.writeln('tina: $message'));
      final steerFile = File(steeringPathForStatus(statusPath));
      // The exit record is the file's last word: once it is written, a
      // late notification (shutdown) must not write a live view over it.
      var statusClosed = false;
      LiveRunStatus? currentView() {
        try {
          return liveRunStatus(
            log: assembly.host.session.loop.log,
            approvalPending: switch (assembly.terminal) {
              SessionTerminal(:final questions) => questions.pending.isNotEmpty,
              _ => false,
            },
            steerPending: steerFile.existsSync(),
          );
        } catch (_) {
          return null; // a view is never worth a run
        }
      }

      void refreshStatus() {
        if (statusClosed) return;
        final view = currentView();
        if (view == null) return;
        unawaited(statusFile.refresh(
            RunStatusFile.liveRecord(assembly.host.session.id, view)));
      }

      // A steer arriving is the one change the session itself does not
      // announce: a directory watch (an event, never a tick) refreshes
      // the view for the steer file alone.
      StreamSubscription<FileSystemEvent>? steerWatch;
      try {
        steerWatch = Directory(steerFile.parent.path).watch().listen(
          (event) {
            if (event.path == steerFile.path) refreshStatus();
          },
          onError: (Object _) {},
        );
      } on FileSystemException {
        // No directory watching here: the flag refreshes on the next
        // session change instead.
      }

      final connection = assembly.host.connect();
      // Session notices — the sandbox's one-time warning, a skipped plugin —
      // are how the app tells a user something; a headless run has no
      // transcript, so they go to stderr as they arrive.
      final notices = switch (assembly.terminal) {
        SessionTerminal(:final notices) => notices,
        _ => null,
      };
      var noticeSeq = -1;
      void drainNotices() {
        for (final entry in notices?.retained ?? const <SessionNotice>[]) {
          if (entry.seq <= noticeSeq) continue;
          noticeSeq = entry.seq;
          stderr.writeln('tina: ${entry.text}');
        }
      }

      var finished = false;
      try {
        drainNotices();
        final id = connection.requestWindow.id('cli');
        final request = connection.submitOperation(
          selected!.owner,
          command.operation,
          arguments: operationArguments,
          id: id,
        );
        var afterSeq = -1;
        void drainOutput() {
          drainNotices();
          final page = connection.output(id, afterSeq: afterSeq);
          if (page.missed)
            stderr.writeln('tina: some operation output expired');
          for (final entry in page.entries) {
            (entry.error ? stderr : stdout).writeln(entry.text);
            if (entry.truncated)
              stderr.writeln('tina: operation output truncated');
          }
          afterSeq = page.throughSeq;
        }

        refreshStatus();
        final release = connection.listen((_) {
          drainOutput();
          refreshStatus();
        });
        final interruption = ProcessSignal.sigint.watch().listen((_) {
          final workId = request.snapshot.workId;
          if (workId != null) connection.cancel([workId], reason: 'interrupt');
        });
        try {
          final result = await request.completed;
          drainOutput();
          final notice = result.result?.notice;
          if (notice != null) stderr.writeln('tina: $notice');
          final code = switch (result.state) {
            SessionRequestState.completed => 0,
            SessionRequestState.cancelled => 130,
            // The session refused the operation (plugin off, session busy).
            SessionRequestState.rejected => 78,
            // A failure names its reason and the command prices it (BSD
            // sysexits where one fits); unnamed failures stay 1.
            _ => selected.command.exitCodes[result.result?.reason] ?? 1,
          };
          // Written after the last output line, before the process exits:
          // a harness that sees the file has the whole run behind it —
          // the exit facts beside the run's last live view.
          // Marked finished BEFORE the call: were finishRun itself to
          // throw, the catch below must not run it a second time.
          finished = true;
          statusClosed = true;
          await finishRun(
            statusPath: statusPath,
            status: RunStatus(
              session: assembly.host.session.id,
              exitCode: code,
              state: result.state.name,
              stopReason: result.result?.stopReason?.name,
              reason: result.result?.reason,
              detail: result.result?.detail ?? '',
              turns: turnsIn(assembly.host.session.loop.log),
              view: currentView()?.toMap(),
            ),
            write: statusFile.finish,
            onExit: parsed[onExitOption],
            workingDirectory: workingDirectory,
          );
          return code;
        } finally {
          release();
          await interruption.cancel();
        }
      } catch (error) {
        // The run ended without a result — a throw after the previous
        // status was cleared and, perhaps, after the run was submitted.
        // That end is still an end: it goes to the status file with the
        // code the caller's handler returns (66, below) and to the hook,
        // and the error itself propagates unchanged.
        if (!finished) {
          final detail = '$error';
          statusClosed = true;
          await finishRun(
            statusPath: statusPath,
            status: RunStatus(
              session: assembly.host.session.id,
              exitCode: internalExitCode,
              state: 'failed',
              stopReason: 'error',
              reason: 'internal-error',
              view: currentView()?.toMap(),
              detail: detail.length > 2048
                  ? '${detail.substring(0, 2047)}…'
                  : detail,
              turns: turnsIn(assembly.host.session.loop.log),
            ),
            write: statusFile.finish,
            onExit: parsed[onExitOption],
            workingDirectory: workingDirectory,
          );
        }
        rethrow;
      } finally {
        await steerWatch?.cancel();
        connection.close();
        await assembly.shutdown();
      }
    }

    if (yolo) {
      stderr.writeln(
        '⚠️  yolo mode: requested capabilities are authorized for this launch. '
        'Explicit Yes/No confirmations still require your answer. '
        '${osSandbox ? "OS sandbox is still active; add --no-sandbox to lift it too." : "OS sandbox is off (--no-sandbox)."}\n',
      );
    }

    // The workspace state directory would be committed: ask once, before
    // the full screen takes the terminal. Opens the startup terminal for
    // the question and hands the same terminal on to the app, the way the
    // resume picker does; nothing to ask leaves startup as it was.
    if (stdin.hasTerminal && stdout.hasTerminal) {
      startup = await offerGitignoreOnStartupTerminal(
        workingDirectory,
        startup: startup,
        backend: backend,
      );
    }

    // Attach the renderer and approval dialog to the assembled session.
    final session = TuiSession.wrap(assembly);
    final int result;
    try {
      result = await runTui(session, backend: backend, startup: startup);
    } finally {
      // Native startup can fail before runApp installs its teardown. Release
      // the already assembled plugins/provider and configuration watcher too.
      await session.shutdown();
    }
    // runApp has flushed session stores and restored terminal modes.
    void showResumeCommand() {
      final historyPath =
          storePath ?? defaultSessionStorePath(workingDirectory);
      if (!File(historyPath).existsSync() ||
          !resumableSessions(
            historyPath,
          ).any((saved) => saved.id == assembly.host.session.id))
        return;
      stdout.writeln('\nResume this session:');
      final command = sessionResumeCommand(
        sessionId: assembly.host.session.id,
        workingDirectory: workingDirectory,
        configPath: configPath,
        storePath: storePath,
        backend: parsed[backendOption],
      );
      stdout.writeln('  $command');
    }

    if (restartRoot == null) {
      showResumeCommand();
      return result;
    }
    if (terminalDevice == null) {
      stderr.writeln(
        'tina: update installed; automatic restart could not '
        'find the terminal device. Run tina --continue to reopen it.',
      );
      showResumeCommand();
      return result;
    }
    return await restartInTerminal('$restartRoot/bin/tina', [
      '--cwd',
      workingDirectory,
      '--config',
      path,
      '--backend',
      backend,
      if (!osSandbox) '--no-sandbox',
      if (storePath != null) ...['--store', storePath],
      if (restartSession != null) ...['--resume', restartSession!],
    ], terminalDevice: terminalDevice);
  } catch (e) {
    startup?.close();
    stderr.writeln('tina: $e');
    return internalExitCode;
  } finally {
    startup?.close();
  }
}

/// Resolves `--engine` to a spawned engine process: `wasm` picks the host
/// binary (--engine-host, then TINA_WASM_HOST, then PATH), anything else
/// is a path to a pipes-speaking engine. Args after the binary follow the
/// wasm-host convention (preopens + TINA_ENGINE_* environment).
///
/// Returns the process plus the component-cache preflight notice (null
/// when the cache is on).
Future<({EngineProcess engine, String? cacheNotice})> startRemoteEngine({
  required String spec,
  String? hostOverride,
  String? extraArgs,
  required String workingDirectory,
  required String configPath,
  required String storePath,
  String? resumeSessionId,
  required bool yolo,
  ({String? dir, String? notice}) Function()? prepareCache,
}) async {
  final host = switch ((spec, hostOverride)) {
    (_, final override?) => override,
    ('wasm', null) when Platform.environment['TINA_WASM_HOST']?.isNotEmpty ==
        true =>
      Platform.environment['TINA_WASM_HOST']!,
    ('wasm', null) => 'tina-wasm-host',
    _ => spec,
  };
  if (host != 'tina-wasm-host' && !File(host).existsSync()) {
    throw StateError('engine host not found: $host');
  }
  // The active registry plugin mounts through the existing
  // --plugin-component path; grants are the host-accepted subset of what
  // the installer recorded (plugin_commands.dart consent).
  final plugin = await activeRegistryPlugin(
      globalConfigPath: globalPluginRegistryConfigPath());
  // The compiled-component cache (commit 29): preflighted, never a
  // startup risk — an unusable directory launches without the flag and
  // surfaces one notice instead.
  final cache = prepareCache?.call() ?? prepareWasmComponentCache();
  final argv = wasmEngineArgv(
    hostPath: host,
    workingDirectory: workingDirectory,
    configPath: configPath,
    storePath: storePath,
    resumeSessionId: resumeSessionId,
    yolo: yolo,
    componentCache: cache.dir,
    extraArgs: (extraArgs ?? '')
        .split(RegExp(r'\s+'))
        .where((argument) => argument.isNotEmpty)
        .toList(),
    pluginComponent: plugin?.componentPath,
    pluginOrigin: plugin?.origin,
    pluginHash: plugin?.artifactHash,
    pluginBuilt: plugin?.builtAt,
    pluginGrants: plugin?.grants
            .where((g) => !g.contains(':'))
            .toList() ??
        const [],
  );
  final process = await EngineProcess.start(argv,
      workingDirectory: workingDirectory);
  // The flag guard: a host built without --component-cache support
  // (the v0.10.16 release runner) REJECTS unknown flags, so passing it
  // would kill every launch. If the host dies before ready naming the
  // flag as unknown, relaunch once without it — the cache stays off
  // with one notice. Self-retiring: hosts that accept the flag never
  // trip this.
  var retriedWithoutCache = false;
  final engine = await _guardComponentCacheFlag(process, () async {
    retriedWithoutCache = true;
    final fallback = await EngineProcess.start(
        List.of(argv)..removeWhere((a) => a.startsWith('--component-cache=')),
        workingDirectory: workingDirectory);
    return fallback;
  });
  return (
    engine: engine,
    cacheNotice: cache.notice ?? (retriedWithoutCache ? _cacheFlagNotice : null),
  );
}

/// The one-line notice when the launch was retried without the cache
/// because the host rejected the flag.
const _cacheFlagNotice =
    'wasm component cache skipped: this host build does not support '
    '--component-cache (relaunched without it)';

/// Awaits [engine]'s readiness; when the host died before ready
/// specifically because it does not know `--component-cache`, retries
/// via [relaunch] (which omits the flag) and returns the replacement.
/// Any other failure propagates unchanged.
Future<EngineProcess> _guardComponentCacheFlag(EngineProcess engine,
    Future<EngineProcess> Function() relaunch) async {
  try {
    await engine.ready;
    return engine;
  } catch (error) {
    final tail = engine.stderrTail;
    if (tail.contains('Unknown argument') &&
        tail.contains('--component-cache')) {
      await engine.stop();
      return await relaunch();
    }
    rethrow;
  }
}

/// The resume hint for a remote-engine session: the same command, plus the
/// engine selection that makes the next start find it again.
String _remoteResumeHint({
  required String sessionId,
  required String store,
  required String workingDirectory,
  String? configPath,
  String? storePath,
  String? backend,
  required String engine,
}) {
  if (!File(store).existsSync() ||
      !resumableSessions(store, wasm: true).any((saved) => saved.id == sessionId)) {
    return '';
  }
  final command = sessionResumeCommand(
    sessionId: sessionId,
    workingDirectory: workingDirectory,
    configPath: configPath,
    storePath: storePath,
    backend: backend,
  );
  return '\nResume this session:\n  $command --engine $engine';
}
