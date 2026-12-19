import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina/src/acp/acp_jsonrpc.dart';

final class _Endpoint {
  _Endpoint() {
    connection = AcpConnection(
      input: _input.stream,
      emit: (line) async {
        _output.add(jsonDecode(line));
      },
      log: (m, [e, s]) {},
    );
  }
  final _input = StreamController<List<int>>();
  final _output = StreamController<Object?>.broadcast();
  late final AcpConnection connection;

  void feed(Object message) =>
      _input.add(utf8.encode('${jsonEncode(message)}\n'));

  Future<Map<String, Object?>> next() async =>
      Map<String, Object?>.from(await _output.stream.first as Map);

  Future<void> close() async {
    connection.close();
    await _input.close();
    await _output.close();
  }
}

void main() {
  test('parse error and unknown method return JSON-RPC errors', () async {
    final endpoint = _Endpoint();
    addTearDown(endpoint.close);
    final errors = <Map<String, Object?>>[];
    final sub = endpoint._output.stream.listen((message) {
      if (message is Map && message['error'] != null) {
        errors.add(Map<String, Object?>.from(message));
      }
    });
    endpoint._input.add(utf8.encode('not json\n'));
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect((errors.last['error'] as Map)['code'], AcpErrorCode.parseError);

    endpoint.feed({
      'jsonrpc': '2.0',
      'id': 7,
      'method': 'missing/method',
      'params': {},
    });
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(errors.last['id'], 7);
    expect((errors.last['error'] as Map)['code'], AcpErrorCode.methodNotFound);
    await sub.cancel();
  });

  test('handler AcpError carries code, message and data', () async {
    final endpoint = _Endpoint();
    addTearDown(endpoint.close);
    endpoint.connection.onRequest('x', (params) {
      throw const AcpError(AcpErrorCode.resourceNotFound, 'gone', {
        'sessionId': 's9',
      });
    });
    endpoint.feed({'jsonrpc': '2.0', 'id': 'a', 'method': 'x', 'params': {}});
    final response = await endpoint.next();
    expect(response['id'], 'a');
    final error = response['error'] as Map;
    expect(error['code'], AcpErrorCode.resourceNotFound);
    expect(error['message'], 'gone');
    expect((error['data'] as Map)['sessionId'], 's9');
  });

  test('bidirectional requests correlate independently', () async {
    final left = _Endpoint();
    final right = _Endpoint();
    addTearDown(left.close);
    addTearDown(right.close);
    // Wire each endpoint's output to the other's input.
    final relays = <StreamSubscription<Object?>>[];
    void relay(_Endpoint from, _Endpoint to) {
      relays.add(
        from._output.stream.listen((message) {
          if (message != null) to.feed(message);
        }),
      );
    }

    relay(left, right);
    relay(right, left);
    right.connection.onRequest(
      'echo',
      (params) async => {'value': params['value']},
    );
    final result = await left.connection.sendRequest('echo', {'value': 42});
    expect((result as Map)['value'], 42);
    for (final relay in relays) {
      await relay.cancel();
    }
  });
}
