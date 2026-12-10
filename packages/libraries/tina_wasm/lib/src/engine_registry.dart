/// The wasm engine's plugin registry: the portable subset of the
/// first-party set, registered exactly as the native catalog registers
/// its members — the bundled system instruction and portable classes (provider
/// policy, mode controls, approvals channel, session controls), with
/// `tina/tools` provided by the portable file-tools plugin.
library;

import 'package:tina_approvals/tina_approvals.dart' as tina_approvals;
import 'package:tina_activity/tina_activity.dart' show ActivityPlugin;
import 'package:tina_context/tina_context.dart'
    show
        ContextPlugin,
        contextBudgetSetting,
        contextResponseReserveSetting,
        defaultContextBudgetTokens,
        defaultContextResponseReserveTokens;
import 'package:tina_grok_guard/tina_grok_guard.dart' show GrokGuardPlugin, grokGuardDefinition;
import 'package:tina_tasks/tina_tasks.dart' show TasksPlugin;
import 'package:tina_chat/tina_chat.dart'
    show ChatPlugin, terminalAlertsSetting;
import 'package:tina_host/tina_host.dart' hide PluginManager;
import 'package:tina_mode/tina_mode.dart';
import 'package:tina_plugin_registry/build_flow.dart' show LocalPluginBuild;
import 'package:tina_tools/tina_tools.dart' as tt;
import 'package:tina_session_controls/tina_session_controls.dart';
import 'package:tina_engine_2/tina_engine_2.dart' show AgentPlugin, TurnContext;

import 'package:tina_core/src/command.dart' show Command;
import 'package:tina/src/session_context.dart';

import 'portable_tools_plugin.dart';
import 'plugin_admin.dart';
import 'registry_port.dart';
import 'plugin_manager.dart';
import 'remote_prompt_plugin.dart';
import 'wasm_persistence_plugin.dart';
import 'wasi_session_store.dart';

/// `tina/mode-policy`, as the native catalog's tools plugin provides it.
const modePolicySource = PluginCapability<ModePolicySource>('tina/mode-policy');

/// The model access the host requires a provider plugin to supply.
const modelAccess = PluginCapability<ModelAccess>('tina/model-access');

/// `tina/tools`, provided by the portable plugin.
const toolProvider = PluginCapability<ModePolicySource>('tina/tools');

// The delivery-channel capability, exactly as the native catalog sees it.
const approvalChannel = tina_approvals.approvalChannel;

// The approval requester the tools plugin routes asks through.
const approvalRequester = tina_approvals.approvalRequester;

// The tools session source, exactly as the native catalog's context
// plugin consumes it (PortableToolsPlugin implements the interface).
final toolSession = tt.toolProvider;

// `tina/context`, as the native catalog serves it.
const _workingContext = PluginCapability<ContextPlugin>('tina/working-context');

/// The wasm registry: every first-party plugin whose dependency tree
/// compiles without `dart:io`/`dart:ffi`, driven by the same definitions
/// the native catalog uses. [persistenceStore], when the composition
/// root loaded one, registers `tina/persistence` over the WASI store —
/// the config's enabled list still decides whether a session uses it,
/// and [onPersistence] receives the created plugin (the root flushes it
/// at shutdown).
///
/// The wasm-plugin-admin plugin is a built-in first-party plugin of the
/// wasm leg (owner ruling, v0.10.12): mounted on EVERY wasm session,
/// not only when the remote-prompt extension is selected. Its guardrail
/// is the consent + capability machinery, not the remote-prompt opt-in
/// it originally piggybacked on. [includeRemotePromptPlugin] gates only
/// the remote-prompt extension itself.
PluginRegistry<SessionPluginContext> wasmEngineRegistry({
  WasiSessionStore? persistenceStore,
  void Function(WasmPersistencePlugin plugin)? onPersistence,
  bool includeRemotePromptPlugin = false,
  required PromptPluginHostBridge remotePromptHost,

  /// The attached plugin artifact's provenance from the launch
  /// environment (TINA_ENGINE_PLUGIN_ORIGIN/HASH/BUILT), for
  /// /plugins status. Null keeps status as it was.
  PluginArtifactOrigin? pluginArtifact,

  /// Dispatches the bundled prompt and the admin plugin's user mounts over
  /// the host's `tina:plugin-admin/registry` import.
  required PluginRegistryPort pluginRegistryPort,
}) {
  // One lease book shared by the prompt adapter and the /plugins command:
  // the manager is the single writer, the adapter derives its lease from
  // it, so a reload from the command is adopted by the next prompt. The
  // book exists even when the remote prompt is not selected — the admin
  // plugin then owns it alone and it stays idle (nothing attached) until
  // an extension opens a lease.
  final promptManager = PluginManager(bridge: remotePromptHost);
  PluginDefinition<SessionPluginContext> bundled(
    PluginDefinition<SessionPluginContext> definition, {
    required String artifact,
    bool prompt = false,
    bool input = false,
  }) {
    pluginRegistryPort.declareBundled(
      id: definition.id, artifact: artifact, prompt: prompt, input: input,
    );
    return definition;
  }

  return PluginRegistry<SessionPluginContext>(
    requiredCapabilities: [modelAccess],
    definitions: [
      if (persistenceStore != null)
        PluginDefinition<SessionPluginContext>(
          'tina/persistence',
          (c) {
            final plugin = WasmPersistencePlugin(
              store: persistenceStore,
              settings: c.settings,
            );
            onPersistence?.call(plugin);
            return plugin;
          },
          live: false,
          description:
              'Saves conversations in the preopened store, resumes sessions.',
        ),
      bundled(
        PluginDefinition<SessionPluginContext>(
          _SystemInstructionComponent.pluginId,
          (_) => _SystemInstructionComponent(pluginRegistryPort),
          description: 'Supplies the agent identity and base instructions for conversations.',
        ),
        artifact: _SystemInstructionComponent.artifact,
        prompt: true,
      ),
      PluginDefinition<SessionPluginContext>(
        'tina/providers',
        (c) => c.providerPolicy!,
        provides: [modelAccess],
        // Structural: a packaged session engine cannot serve a session
        // without its provider, even when the config names only unknown
        // plugins (those are skipped and recorded instead).
        alwaysSelected: true,
        description: 'Connects configured models and providers and enforces request and token limits.',
      ),
      PluginDefinition.dependingOn<SessionPluginContext, ModePolicySource>(
        'tina/mode',
        dependency: modePolicySource,
        create: (c, source) => ModeControlsPlugin(source.modePolicy),
        live: true,
        description: 'Adds mode controls for the tools permission policy.',
      ),
      PluginDefinition.dependingOn<
        SessionPluginContext,
        tina_approvals.ApprovalRequester
      >(
        'tina/tools',
        dependency: approvalRequester,
        create: (c, approvals) {
          // Capability-typed (commit 28): the portable plugin's
          // approvals seam, reached by check — a foreign payload mounts
          // uninstrumented instead of cast-and-throw.
          final plugin = c.tools;
          if (plugin is PortableToolsPlugin) plugin.attachApprovals(approvals);
          return plugin;
        },
        provides: [toolProvider, modePolicySource, toolSession],
        description: 'File tools (read, write, edit) over the preopened workspace with permission policy.',
      ),
      tina_approvals.approvalsDefinition<SessionPluginContext>(),
      PluginDefinition<SessionPluginContext>(
        'tina/approvals-stream',
        (_) => tina_approvals.StreamApprovalChannel(),
        provides: [approvalChannel],
        description: 'Delivers approval requests to the attached client over the pipes protocol.',
      ),
      PluginDefinition<SessionPluginContext>(
        'tina/session-controls',
        (c) => SessionControlsPlugin(
          terminal: c.terminal,
          modelCatalog: c.modelCatalog,
          currentModel: c.currentModel,
          switchModel: c.switchModel,
        ),
        description: 'Conversation controls (model, reasoning, stop).',
      ),
      // The live chat projection: token streaming reaches the attached front
      // end as `tina/chat-tui` feature previews in snapshot events. The same
      // definition the native catalog serves (snapshot_catalog maps it).
      PluginDefinition<SessionPluginContext>(
        'tina/chat-tui',
        (c) => ChatPlugin(
          model: c.model,
          tokenCap: c.limits.sessionTokens,
          currentTokenCap: () => c.currentLimits.sessionTokens,
          showSessionId: c.openStore != null,
          terminalAlertsEnabled: () =>
              c.settings?.read(terminalAlertsSetting).value ?? true,
          sessionTokens: c.providerPolicy == null
              ? null
              : () => c.providerPolicy!.sessionTokens,
          sessionEstimatedTokens: c.providerPolicy == null
              ? null
              : () => c.providerPolicy!.sessionEstimatedTokens,
        ),
        description:
            'Projects the live conversation preview (streaming tokens, model, '
            'token spend) to the attached front end.',
        live: true,
      ),
      // The same portable plugins the native catalog registers, in its
      // order: the guard, the status-bar markers, the activity browser,
      // the task queue, and the working-context pair. The context plugin
      // runs its in-memory shape here: the experimental file mirror is a
      // native-only slice (dart:io + the console viewer); budgets and
      // observation are served unchanged.
      bundled(
        grokGuardDefinition<SessionPluginContext>(
          inspectInput: (text) => pluginRegistryPort.onInput(
            id: GrokGuardPlugin.pluginId, text: text,
          ),
        ),
        artifact: 'grok-guard.component.wasm',
        input: true,
      ),
      PluginDefinition<SessionPluginContext>(
        'tina/token-rate-tui',
        (_) =>
            PresentationPlugin<void>(id: 'tina/token-rate-tui', source: null),
        live: true,
        description: 'Shows a live tokens-per-second gauge for the active model turn in the status bar.',
      ),
      PluginDefinition<SessionPluginContext>(
        'tina/activity-tui',
        (c) => ActivityPlugin(terminal: c.terminal, printTranscript: false),
        live: true,
        description: 'Shows tool progress, results, file diffs and subagent activity in the activity browser.',
      ),
      PluginDefinition<SessionPluginContext>(
        'tina/tasks',
        (c) => TasksPlugin(terminal: c.terminal),
        live: true,
        description: 'Maintains a queue of follow-up tasks distinct from the plan, and auto-advances when the current task completes.',
      ),
      PluginDefinition.dependingOn<SessionPluginContext, tt.ToolSessionSource>(
        'tina/context',
        dependency: toolSession,
        provides: [_workingContext],
        settings: [contextBudgetSetting, contextResponseReserveSetting],
        create: (c, _) => ContextPlugin(
          readResponseReserveTokens: () =>
              c.settings?.read(contextResponseReserveSetting).value ??
              defaultContextResponseReserveTokens,
          readBudgetTokens: () =>
              c.settings?.read(contextBudgetSetting).value ??
              defaultContextBudgetTokens,
        ),
        description: 'Experimental: lets the agent edit its working conversation through a temporary file. Preserves the original log and pauses automatic and manual compaction while loaded. Changes require restart. The wasm build serves budgets and observation; the file mirror is native-only.',
        live: false,
      ),
      PluginDefinition.dependingOn<SessionPluginContext, ContextPlugin>(
        'tina/context-tui',
        dependency: _workingContext,
        create: (c, _) => PresentationPlugin<void>(
          id: 'tina/context-tui',
          source: null,
          commands: [
            Command(
              name: 'context',
              description: 'inspect accepted working context and edits',
              allowWhileRunning: true,
              handler: (_) => c.terminal.writeln(
                'The context viewer requires the interactive console.',
              ),
            ),
          ],
        ),
        description: 'Adds /context to inspect accepted working messages, estimated tokens, pending file edits and the latest accepted changes. Requires tina/context.',
        live: true,
      ),
      if (includeRemotePromptPlugin)
        PluginDefinition<SessionPluginContext>(
          RemotePromptPlugin.pluginId,
          (_) => RemotePromptPlugin(remotePromptHost, manager: promptManager),
          live: true,
          description: 'Adds one host-mediated prompt section per turn.',
        ),
      // Mounted on every wasm session (owner ruling, v0.10.12): a plain
      // session gets the lifecycle tools and the capability prompt section
      // too, with the lease book idle until an extension opens one.
      PluginDefinition<SessionPluginContext>(
        WasmPluginAdminPlugin.pluginId,
        (c) {
          // Consent for a new artifact hash is a human decision routed
          // through the session's mode policy (humanOnly: no auto-mode
          // classifier may approve a build install). Without the policy
          // capability the seams stay partial and the tool reports the
          // honest fallback.
          final policy = c.capability<ModePolicySource>();
          final consentPrompt = policy == null
              ? null
              : (LocalPluginBuild build) async {
                  // A build install mounts with NO grants (the capability
                  // gate stays) and compiles with the local toolchain —
                  // nothing network-scoped happens in it. The compiler
                  // add-on's ask (LocalPluginBuild.consentQuestion) is
                  // network-scoped by nature and tagged so.
                  final download = build.consentQuestion != null;
                  final decision = await policy.modePolicy.request(
                    operation: download
                        ? 'download the Dart compiler add-on'
                        : 'install local plugin build',
                    target: '${build.name} ${build.version}',
                    reason:
                        build.consentQuestion ??
                        'Install the locally built plugin '
                        '${build.name} (hash ${build.hash.substring(0, 12)}…)? '
                        'Consent is remembered per artifact hash.',
                    humanOnly: true,
                    context: {
                      'permission_scope': download ? 'network-download' : 'local-build',
                      'authorization_identity': download
                          ? 'compiler-install/${build.version}'
                          : 'plugin-build/${build.name}',
                      'required_permissions': <String>[
                        if (download) 'network',
                      ],
                      'grants': 'none (the capability gate stays)',
                    },
                  );
                  return switch (decision) {
                    tina_approvals.ApprovalDecision.allow ||
                    tina_approvals.ApprovalDecision.allowAlways ||
                    tina_approvals.ApprovalDecision.allowWorkspace ||
                    tina_approvals.ApprovalDecision.allowGlobal => true,
                    _ => false,
                  };
                };
          return WasmPluginAdminPlugin(
            artifact: pluginArtifact,
            manager: promptManager,
            terminal: c.terminal,
            registry: pluginRegistryPort,
            consentPrompt: consentPrompt,
          );
        },
        description:
            'Wasm plugin status and reload (/plugins) plus the '
            'agent lifecycle tools (plugin_build/plugin_reload/plugin_status).',
      ),
    ],
  );
}

/// Dispatch the bundled component at the same point in the prompt as the
/// native system instruction. The admin plugin dispatches user mounts later.
final class _SystemInstructionComponent extends AgentPlugin {
  const _SystemInstructionComponent(this.registry);

  static const pluginId = 'tina/system-instruction';
  static const artifact = 'system-instruction.component.wasm';
  final PluginRegistryPort registry;

  @override
  String get id => pluginId;

  @override
  int get order => 5;

  @override
  Future<void> onPrompt(TurnContext c) async {
    try {
      final section = await registry.prompt(
        id: id,
        sessionId: c.input.id,
        model: c.modelName,
      );
      if (!c.cancelled) c.promptSections.add(section);
    } on PluginBuildViaRegistryException catch (error) {
      throw StateError(
        'Could not run $id (${error.label}). Check that '
        '$artifact is installed beside tina-wasm-host.',
      );
    }
  }
}
