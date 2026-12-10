import 'package:tina_engine_2/component_hooks.dart';

const id = 'tina/grok-guard';
const description =
    'Asks for Yes/No confirmation before sending a message containing grok. No cancels the message.';

const hooks = ComponentHooks(onInput: onInput);

InputAction onInput(String text) => text.toLowerCase().contains('grok')
    ? const ConfirmInput(
        operation: 'Send message?',
        target: 'user input',
        reason: question,
        ifDenied: 'message declined')
    : const Proceed();

const question =
    'Your message contains grok, this is a no-no. Are you sure you want to proceed?';
