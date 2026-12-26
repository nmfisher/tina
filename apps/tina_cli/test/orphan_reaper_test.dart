/// The subreaper: a command's orphaned descendant is re-parented to this
/// process (not PID 1), keeps its command's session, and is reaped when
/// it dies — its `/proc` entry disappears and no zombie is left under
/// this process. The VM does the reaping; tina only claims the orphans.
library;

import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';
import 'package:tina/src/orphan_reaper.dart';
import 'package:tina_tools/tina_tools.dart';

/// `/proc/<pid>/stat` after the `comm`: state, ppid, pgrp, session.
({String state, int ppid, int session})? _stat(int pid) {
  try {
    final text = File('/proc/$pid/stat').readAsStringSync();
    final fields = text.substring(text.lastIndexOf(')') + 2).split(RegExp(r'\s+'));
    return (state: fields[0], ppid: int.parse(fields[1]), session: int.parse(fields[3]));
  } on FileSystemException {
    return null;
  } on FormatException {
    return null;
  }
}

/// This process's zombie children, by /proc.
List<int> _zombieChildren() {
  final out = <int>[];
  for (final entry in Directory('/proc').listSync()) {
    final pid = int.tryParse(entry.uri.pathSegments.where((s) => s.isNotEmpty).last);
    if (pid == null) continue;
    final stat = _stat(pid);
    if (stat != null && stat.ppid == pid_self && stat.state == 'Z') out.add(pid);
  }
  return out;
}

final int pid_self = pid;

ProcessRequest request(List<String> arguments) => (
      command: '/bin/sh',
      arguments: arguments,
      workingDirectory: null,
      environment: null,
      stdin: null,
      timeout: const Duration(seconds: 10),
    );

void main() {
  final linux = Platform.isLinux;
  setUpAll(() async {
    final library = (await Isolate.resolvePackageUri(
      Uri.parse('package:tina/tina.dart'),
    ))!;
    configureCapturedProcessLauncher(Platform.resolvedExecutable, [
      '--packages=${await Isolate.packageConfig}',
      library.resolve('../test/fixtures/process_launcher.dart').toFilePath(),
      '--internal-process-launch',
    ]);
  });

  test('failed setup gives a startup notice only on Linux', () async {
    final notices = <String>[];
    for (final linux in [false, true]) {
      final close = await startOrphanReaper(
          linux: linux, enable: () => false, notice: notices.add);
      await close();
      expect(notices.length, linux ? 1 : 0);
    }
    expect(notices.single, contains('subreaper setup failed'));
  });

  test('the attribute is set and readable', () {
    expect(becomeChildSubreaper(), isTrue);
    expect(isChildSubreaper(), isTrue);
    expect(becomeChildSubreaper(), isTrue, reason: 'idempotent');
  }, skip: linux ? false : 'Linux only');

  test(
      'an orphaned descendant is re-parented here, keeps its command\'s '
      'session, and is reaped when it dies — no zombie', () async {
    final stop = await startOrphanReaper();
    addTearDown(stop);
    // sh (a session leader, through the trampoline) backgrounds a sleep
    // and exits at once. Redirect inherited pipes so the tracked shell
    // is fully drained and gone well before the orphan exits.
    final done = await const IoProcessRunner()
            .run(request(['-c', r'sleep 2 </dev/null >/dev/null 2>&1 & echo "orphan pid $!"']))
        as CommandCompleted;
    final orphan = int.parse(
        RegExp(r'orphan pid (\d+)').firstMatch(done.stdout)!.group(1)!);
    // Reparented to this process, in the dead command's session —
    // neither ours nor its own (the reaper's candidate shape, had one
    // been needed).
    final alive = _stat(orphan)!;
    expect(alive.state, isNot('Z'));
    expect(alive.ppid, pid_self);
    expect(alive.session, isNot(pid_self));
    expect(alive.session, isNot(orphan));
    // No further commands are started before the orphan dies; reaped by the VM as it does — the
    // /proc entry is gone, nothing lingers as a zombie under us.
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (_stat(orphan) != null && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(_stat(orphan), isNull, reason: 'reaped, not a zombie');
    expect(_zombieChildren(), isEmpty);
  }, skip: linux ? false : 'Linux only', timeout: const Timeout(Duration(seconds: 60)));
}
