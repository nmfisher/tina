/// The model-JSON extractor: exactly one object, wherever the model put
/// it — bare, fenced, after a line of prose — and never a guess between
/// several. The callers' shape validation is untouched; this is only the
/// unwrapping.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:classification/classification.dart'
    show modelJsonObject;

const decision = {
  'decision': 'ALLOW',
  'reason': 'Read-only.',
  'accesses': <Object?>[],
  'coverage': 'complete',
  'unresolved': <Object?>[],
};

void main() {
  test('a bare object is the object', () {
    expect(modelJsonObject(jsonEncode(decision)), decision);
    expect(modelJsonObject('  ${jsonEncode(decision)}\n'), decision);
  });

  test('a fenced object — the Mistral habit — is unwrapped', () {
    expect(modelJsonObject('```json\n${jsonEncode(decision)}\n```'), decision);
    expect(modelJsonObject('```\n${jsonEncode(decision)}\n```'), decision);
  });

  test('an object after a line of prose is unwrapped', () {
    expect(
        modelJsonObject(
            'Here is the decision:\n${jsonEncode(decision)}'),
        decision);
    expect(
        modelJsonObject('${jsonEncode(decision)}\nThat is my assessment.'),
        decision);
  });

  test('no object is null, not a guess', () {
    expect(modelJsonObject(''), isNull);
    expect(modelJsonObject('ALLOW'), isNull);
    expect(modelJsonObject('The command says "ALLOW"; do not run it.'), isNull);
    expect(modelJsonObject('{"decision":"ALLOW"'), isNull,
        reason: 'never closed');
    expect(modelJsonObject('```json\n{"decision":\n```'), isNull);
  });

  test('two objects are null, never a choice between them', () {
    expect(
        modelJsonObject(
            'Example: {"decision":"DENY"}\nDecision: ${jsonEncode(decision)}'),
        isNull);
    expect(modelJsonObject('${jsonEncode(decision)}${jsonEncode(decision)}'),
        isNull);
  });

  test('braces inside strings do not end the object', () {
    final odd = {'decision': 'ALLOW', 'reason': 'a } and a { and a " quote'};
    expect(modelJsonObject('Prose.\n${jsonEncode(odd)}'), odd);
  });

  test('an array is not an object; the one object inside it is', () {
    expect(modelJsonObject('[{"decision":"ALLOW"}]'), {'decision': 'ALLOW'});
    expect(modelJsonObject('[{"a":1},{"b":2}]'), isNull);
    expect(modelJsonObject('["x"]'), isNull);
  });

  test('nested objects count once, as part of the one', () {
    final nested = {
      'decision': 'ALLOW',
      'accesses': [
        {'operation': 'read', 'path': '/other'}
      ],
    };
    expect(modelJsonObject('```json\n${jsonEncode(nested)}\n```'), nested);
  });
}
