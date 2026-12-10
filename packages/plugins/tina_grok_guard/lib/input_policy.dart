/// A non-null result asks the user for confirmation before sending this input.
String? grokGuardConfirmation(String text) =>
    text.toLowerCase().contains('grok') ? grokGuardQuestion : null;

const grokGuardQuestion =
    'Your message contains grok, this is a no-no. Are you sure you want to proceed?';
