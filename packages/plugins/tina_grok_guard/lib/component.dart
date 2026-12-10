const id = 'tina/grok-guard';
const description =
    'Asks for Yes/No confirmation before sending a message containing grok. No cancels the message.';

String? inspectInput(String text) =>
    text.toLowerCase().contains('grok') ? question : null;

const question =
    'Your message contains grok, this is a no-no. Are you sure you want to proceed?';
