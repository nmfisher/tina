import 'package:test/test.dart';
import 'package:tina_goals/tina_goals.dart';

void main() {
  test('a goal value is stdin, a file, a doubled @, or the text itself', () {
    expect(goalSource('-'), (stdin: true, file: null, text: ''));
    expect(goalSource('@goal.txt'),
        (stdin: false, file: 'goal.txt', text: ''));
    expect(goalSource("@@alice's PR: fix the flaky test"),
        (stdin: false, file: null, text: "@alice's PR: fix the flaky test"));
    expect(goalSource('ship it'), (stdin: false, file: null, text: 'ship it'));
    // The doubled form loses exactly one @.
    expect(goalSource('@@@tmp/goal.txt'),
        (stdin: false, file: null, text: '@@tmp/goal.txt'));
  });

  test('the parse-time check leaves sources to prepare and checks a doubled @',
      () {
    for (final value in ['-', '@goal.txt', '@@ok', '@@   ']) {
      expect(() => goalOption.validate!(value), returnsNormally,
          reason: value);
    }
    // A doubled @ is text and gets the text rule: 501 characters behind
    // the escape is too long, and '@@   ' is the one-character goal '@'.
    expect(() => goalOption.validate!('@@${'x' * 501}'), throwsFormatException,
        reason: '501 characters of text behind the escape');
  });
}
