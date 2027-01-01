/// The raise-a-hand tool: the model asks permission to put ONE
/// self-contained question to a stronger model, a human approves exactly
/// what will be sent, and the answer comes back as advice.
///
/// The order is the contract:
///
/// 1. **Validate** the call — a question, self-contained. A question that
///    leans on something only this session has ("the file I just read",
///    "as discussed above") is refused as a tool validation error, with
///    the fix in the message, before anything is approved or sent: the
///    consult model would see none of that, so the consult could only
///    fail.
/// 2. **Nothing configured, nothing asked.** With no consult model
///    setting the tool answers "no consult model configured" — never a
///    fallback to some other model, never a silent failure.
/// 3. **A human approves every consult.** The question and context go to
///    the approval channel as a confirmation — the same channel command
///    approvals use, inline in the TUI and over the pipes stream headless
///    — rendered in full, with the consult model named. A confirmation
///    has only Yes/No: there is no "always allow", no remembered rule, no
///    classifier in front of it (`humanOnly`); yolo does not reach it. The
///    human sees exactly what leaves the machine, before it does.
/// 4. **One shot.** The configured backend's CLI runs once with the
///    approved text, isolated from project files and local sessions.
///    A follow-up requires a new approval.
/// 5. **Advice.** The answer is framed as an external model's advice;
///    tina still owns every action. From the Nth consult in a turn the
///    result also carries the over-use note — information, never a block.
library;

import 'package:tina_approvals/tina_approvals.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_settings/tina_settings.dart';

import 'consult_backends.dart';
import 'settings.dart';

export 'consult_backends.dart';
export 'settings.dart';

/// The plugin id, as the catalog names it.
const consultPluginId = 'tina/consult';

/// The tool's name.
const consultToolName = 'consult';

/// The description the model reads: the load-bearing text, biased to
/// over-use on purpose.
const consultDescription =
    'Consult a stronger model with ONE self-contained question. Use this '
    'whenever you are unsure, unfamiliar with the domain, about to guess, '
    'or have already made an error you cannot explain. A specific, '
    'self-contained question costs little; a wrong guess costs a turn. '
    'Formulate ONE precise question and include ALL context needed to '
    'answer it — code, error text, exact strings — because the stronger '
    'model sees nothing except what you write here: no files, no session '
    'history, no prior conversation. If you find yourself thinking "I '
    'think it works like…", stop and consult instead. Over-use is '
    'preferred to under-use. Every consult is shown to the user for '
    'approval before anything is sent; the answer is advice from an '
    'external model — you still own every action, and you say in your '
    'reply that you consulted.';

/// Asks the user, through the session's approval channel. The shape of
/// `ModePlugin.request` with the named parameters this tool uses, so the
/// catalog passes `source.modePolicy.request` directly.
typedef ConsultApprover = Future<ApprovalDecision> Function({
  required String operation,
  required String target,
  required String reason,
  ApprovalKind kind,
  bool humanOnly,
  Map<String, Object?> context,
});

final class ConsultPlugin extends AgentPlugin {
  ConsultPlugin({
    this.id = consultPluginId,
    ConsultApprover? approve,
    String Function()? readModel,
    String Function()? readCommand,
    int Function()? readNoteAfter,
    ConsultRunner? runner,
  })  : _approve = approve,
        _readCommand = readCommand ?? (() => ''),
        _readModel = readModel ?? (() => ''),
        _readNoteAfter = readNoteAfter ?? (() => 3),
        _runner = runner ?? runConsultProcess;

  /// Reads the settings live at each call, so a write applies at the
  /// next request as declared; no settings stack keeps the defaults
  /// (none configured, note from the third consult on).
  factory ConsultPlugin.configured({
    ScopedSettings? settings,
    ConsultApprover? approve,
  }) =>
      ConsultPlugin(
        approve: approve,
        readCommand: () => settings?.read(consultCommandSetting).value ?? '',
        readModel: () => settings?.read(consultModelSetting).value ?? '',
        readNoteAfter: () =>
            settings?.read(consultNoteAfterSetting).value ?? 3,
      );

  final ConsultApprover? _approve;
  final String Function() _readModel;
  final String Function() _readCommand;
  final int Function() _readNoteAfter;
  final ConsultRunner _runner;

  /// Consults made in the current turn; reset at every turn's start.
  int _consultsThisTurn = 0;

  /// The last approval this plugin asked for, for tests and diagnostics.
  ApprovalKind? lastApprovalKind;
  Map<String, Object?>? lastApprovalContext;
  String? lastPrompt;

  @override
  final String id;

  /// Before the tools plugin, so the ask is the consult's own.
  @override
  int get order => 60;

  @override
  List<ToolSchema> get tools => [
        ToolSchema(
          name: consultToolName,
          description: consultDescription,
          inputSchema: const {
            'type': 'object',
            'properties': {
              'question': {
                'type': 'string',
                'description':
                    'One precise, self-contained question. Include every '
                    'fact needed to answer it; refer to nothing outside '
                    'this call.',
              },
              'context': {
                'type': 'string',
                'description':
                    'Everything the answer depends on, inline: code, error '
                    'text, the exact strings involved. Optional when the '
                    'question alone is complete.',
              },
            },
            'required': ['question'],
          },
        )
      ];

  @override
  void onInput(TurnContext c) => _consultsThisTurn = 0;

  @override
  void mountOn(AgentLoop loop) {
    loop.registerContextExecutor(consultToolName,
        (input, context) => execute(Map<String, Object?>.from(input),
            whenCancelled: context.whenCancelled));
  }

  /// The tool's whole flow; also what the loop's executor calls.
  /// [whenCancelled] completes when the turn is stopped; the approved
  /// CLI is terminated then rather than left running to the timeout.
  Future<ToolResult> execute(Map<String, Object?> input,
      {Future<void>? whenCancelled}) async {
    final question = input['question'];
    final rawContext = input['context'];
    if (question is! String || question.trim().isEmpty) {
      return ToolResult.error(
          'question is required: one precise, self-contained question.');
    }
    if (rawContext != null && rawContext is! String) {
      return ToolResult.error('context must be text');
    }
    final context = rawContext as String?;
    // 1. Self-contained, before anything is approved or sent.
    final reference = sessionLocalReference(question, context ?? '');
    if (reference != null) {
      return ToolResult.error(
          'The consult model cannot see this session — "$reference" points '
          'at something only you have. Include the relevant content inline '
          '(the code, the error text, the exact strings) and rephrase the '
          'question so it stands alone.');
    }
    // 2. Nothing configured, nothing asked.
    final configured = _readModel().trim();
    final commandLine = _readCommand().trim();
    final List<String>? command;
    try {
      command = commandLine.isEmpty ? null : parseConsultCommand(commandLine);
    } on FormatException {
      return ToolResult.error('Invalid tina/consult/command. Nothing was sent.');
    }
    final model = command == null
        ? parseConsultModel(configured)
        : ConsultModel(command.first, null);
    if (model == null) {
      return ToolResult.error(
          'No consult model configured'
          '${configured.isEmpty ? '' : ' ("$configured" is not a known backend)'}. '
          'Nothing was sent. Ask the user to set tina/consult/command or tina/consult/model '
          '(/settings → Plugins → consult) to a backend such as codex or '
          'codex/<model>; until then, reason it through yourself and say '
          'what you are unsure of.');
    }
    final prompt = consultPrompt(question, context ?? '');
    lastPrompt = prompt;

    // 3. A human approves exactly what leaves the machine.
    final approve = _approve;
    if (approve == null) {
      return ToolResult.error(
          'Consults need a human approval and this session has no approval '
          'channel; nothing was sent to ${model.label}.');
    }
    final description = ToolDescription(
      title: 'Consult ${model.label}',
      target: '',
      fields: {
        'Consult model': model.label,
        if (command != null) 'Command': commandLine,
        // Show the same immutable string that will be passed to the runner,
        // including the fixed instructions, separators and final newline.
        'Payload': prompt,
      },
    );
    lastApprovalKind = ApprovalKind.confirmation;
    lastApprovalContext = {
      'permission_scope': 'consult',
      'description': description.toJson(),
      'consult_model': model.reference,
    };
    final decision = await approve(
      operation: 'consult ${model.backend}',
      target: model.reference,
      reason: 'Send the question and context below to ${model.label}? '
          'The consult model sees exactly this text and nothing else — '
          'no files, no history. Its answer is advice; tina still owns '
          'every action.',
      kind: ApprovalKind.confirmation,
      humanOnly: true,
      context: lastApprovalContext!,
    );
    if (decision != ApprovalDecision.allow) {
      return ToolResult.error(
          'The user denied this consult: nothing was sent to '
          '${model.label}. Do not rephrase and retry the same question '
          'without asking the user first.');
    }

    // 4. One shot, with the approved text verbatim.
    _consultsThisTurn++;
    ConsultRun run;
    try {
      final commandLine =
          command ?? consultCommand(model, prompt, outputFile: 'answer.md');
      run = await _runner(commandLine, consultTimeout,
          customPrompt: command == null ? null : prompt,
          whenCancelled: whenCancelled);
    } on Exception catch (e) {
      return ToolResult.error(
          'Consult of ${model.label} failed to start (${e.runtimeType}); '
          'nothing was consulted.');
    }
    if (run.notFound) {
      return ToolResult.error(
          'Consult of ${model.label} did not run: ${redactSecrets(run.stderr.trim())} '
          '— is the ${command?.first ?? (model.backend == 'antigravity' ? 'agy' : 'codex')} CLI installed and on PATH? Nothing '
          'was consulted.');
    }
    if (run.cancelled) {
      return ToolResult.error(
          'The user stopped the turn while ${model.label} was thinking; the '
          'consult was terminated and no answer came back.');
    }
    if (run.timedOut) {
      return ToolResult.error(
          'Consult of ${model.label} exceeded ${consultTimeout.inMinutes} '
          'minutes and was killed; nothing usable came back.');
    }
    final answer = redactSecrets(run.answer);
    if (run.exitCode != 0 || answer.isEmpty) {
      return ToolResult.error(
          'Consult of ${model.label} returned exit code ${run.exitCode} '
          'with no answer'
          '${run.stderr.trim().isEmpty ? '' : ': ${redactSecrets(run.stderr.trim())}'}. '
          'Nothing usable came back; tell the user.');
    }

    // 5. Advice, with the over-use note from the Nth consult on.
    final noteAfter = _readNoteAfter();
    final buffer = StringBuffer()
      ..writeln(adviceFraming(model))
      ..writeln()
      ..write(clipAnswer(answer, consultAnswerCap));
    if (noteAfter > 0 && _consultsThisTurn >= noteAfter) {
      buffer
        ..writeln()
        ..write(consultCountNote(_consultsThisTurn));
    }
    return ToolResult(buffer.toString());
  }
}
