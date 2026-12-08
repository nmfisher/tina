import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/src/compiler_commands.dart';

/// The `tina compiler` subcommand: the explicit form of the compiler
/// add-on's consented install, delegated to the host binary that bakes in
/// the release URL and the verifying digest. A fake host (a shell script)
/// stands in for `tina-wasm-host`, so no download happens here.
void main() {
  late Directory root;
  late File host;

  setUp(() {
    root = Directory.systemTemp.createTempSync('tina-compiler-cli');
    host = File('${root.path}/fake-host')..writeAsStringSync(
        '#!/bin/sh\necho "\$@" >> "${root.path}/argv"\necho "fake host: installing"\n'
        'exit \${FAKE_HOST_EXIT:-0}\n');
    // ignore: avoid_dynamic_calls
    Process.runSync("chmod", ["+x", host.path]);
    File('${root.path}/argv').writeAsStringSync('');
  });

  tearDown(() {
    root.deleteSync(recursive: true);
  });

  test('`compiler install` runs the host with --install-compiler and '
      'relays its exit code', () async {
    final code = await runCompilerSubcommand(
      ['compiler', 'install'],
      hostOverride: host.path,
      environment: {'FAKE_HOST_EXIT': '0'},
    );
    expect(code, 0);
    expect(File('${root.path}/argv').readAsStringSync(), '--install-compiler\n');
  });

  test('a failing install relays the failure', () async {
    final code = await runCompilerSubcommand(
      ['compiler', 'install'],
      hostOverride: host.path,
      environment: {'FAKE_HOST_EXIT': '1'},
    );
    expect(code, 1);
  });

  test('--engine-host selects the host; a missing host is an error', () async {
    final code = await runCompilerSubcommand(
      ['compiler', 'install', '--engine-host', host.path],
      environment: {'FAKE_HOST_EXIT': '0'},
    );
    expect(code, 0);
    final missing = await runCompilerSubcommand(
      ['compiler', 'install', '--engine-host', '${root.path}/absent'],
    );
    expect(missing, 1);
  });

  test('other invocations fall through or say what is wrong', () async {
    expect(await runCompilerSubcommand(['memory', 'list']), isNull);
    expect(await runCompilerSubcommand(['compiler', 'help']), 0);
    expect(await runCompilerSubcommand(['compiler', 'frobnicate']), 2);
  });
}
