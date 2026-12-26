import 'package:tina_settings/tina_settings.dart';

import 'consult_backends.dart' show consultBackends, parseConsultModel, parseConsultCommand;

final consultCommandSetting = SettingDefinition<String>(
  id: 'tina/consult/command',
  label: 'Consult command',
  description: 'Full command line overriding the model preset. Use a trusted standalone '
      'executable. The approved prompt goes to stdin unless an argument is %prompt%. '
      'Return the answer on stdout or use %output% for a private output file.',
  defaultValue: '',
  kind: SettingKind.text,
  scopes: const {SettingScope.session, SettingScope.global},
  applyAt: ApplyAt.nextRequest,
  validate: (value) {
    if (value.trim().isNotEmpty) parseConsultCommand(value);
  },
);

/// The consult model: `<backend>` or `<backend>/<model>`, where backend is
/// one of [consultBackends] (`codex`, `antigravity`). Empty by default —
/// on purpose. Nothing is consulted until the user names a model: a
/// default would be a stronger model the user never chose, asked with
/// their context and their credentials. With no value the `consult` tool
/// still exists and answers "no consult model configured".
final consultModelSetting = SettingDefinition<String>(
  id: 'tina/consult/model',
  label: 'Consult model',
  description: 'The stronger model the consult tool may ask, as '
      '<backend> or <backend>/<model>: codex (the Codex CLI), antigravity '
      '(agy). Isolated runs use CODEX_API_KEY or GEMINI_API_KEY, '
      'respectively. You can specify a model, '
      'for example codex/gpt-5. Empty means none: the tool then refuses '
      'every consult honestly. Every consult is shown to you for approval '
      'before anything is sent.',
  defaultValue: '',
  kind: SettingKind.text,
  applyAt: ApplyAt.nextRequest,
  validate: (value) {
    if (value.trim().isEmpty) return;
    if (parseConsultModel(value) == null) {
      throw FormatException(
          'Use <backend> or <backend>/<model> with backend one of: '
          '${consultBackends.join(', ')}');
    }
  },
);

/// From the Nth consult in one turn on, the result carries a one-line
/// note ("this is consult #N this turn — if the answers are not
/// converging, tell the user directly"). Over-use is the bias, so there
/// is no cap; the note makes over-use visible as information. 0 never
/// notes.
final consultNoteAfterSetting = SettingDefinition<int>(
  id: 'tina/consult/note_after',
  label: 'Note after this many consults in a turn',
  description: 'From the Nth consult in one turn on, the result ends with '
      'a note naming the count and suggesting the user be told directly. '
      'Never a block. 0 turns the note off.',
  defaultValue: 3,
  kind: SettingKind.integer,
  minimum: 0,
  applyAt: ApplyAt.nextRequest,
);

final consultSettings = [consultModelSetting, consultCommandSetting, consultNoteAfterSetting];
