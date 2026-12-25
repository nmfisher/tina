/// Where the orphans of tina's command tree go — and who reaps them.
///
/// Every command runs through the exec trampoline in
/// `process_launcher.dart`: `setsid()`, then `execvp`. tina awaits each
/// command's own exit and the Dart VM reaps every child it started — but
/// a command's DESCENDANTS that outlive their parent (an Xvfb a test
/// runner started, a compiler a build hook spawned, `npm run dev &`)
/// are re-parented to the nearest subreaper ancestor, or to PID 1 when
/// there is none. In an image whose PID 1 is a plain `sleep`, nothing
/// ever reaps them: 680 zombies after one headless session (triage 9).
///
/// On Linux the VM's exit handler waits for children only while it
/// tracks at least one Process. Keep a single pipe reader alive while
/// subreaping so late exits are collected even between commands.
/// A separate waitpid(-1) would race the VM for its tracked children.
library;

import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// `PR_SET_CHILD_SUBREAPER` / `PR_GET_CHILD_SUBREAPER` (linux/prctl.h).
const _prSetChildSubreaper = 36;
const _prGetChildSubreaper = 37;

typedef _PrctlC = Int32 Function(Int32, Uint64, Uint64, Uint64, Uint64);
typedef _PrctlDart = int Function(int, int, int, int, int);

/// Make this process the subreaper of its own tree: descendants orphaned
/// below it are re-parented to it rather than to PID 1, and the VM reaps
/// them as they die. False where it cannot be done — not Linux, or prctl
/// refused (a kernel before 3.4, a seccomp policy) — in which case the
/// orphans go to PID 1 as before and nothing else changes.
bool becomeChildSubreaper() {
  if (!Platform.isLinux) return false;
  try {
    return _setChildSubreaper() == 0 && isChildSubreaper();
  } catch (_) {
    return false;
  }
}

/// Whether this process is a subreaper now (`PR_GET_CHILD_SUBREAPER`
/// writes the answer through prctl's SECOND argument, a pointer to an
/// int — the return value is only the error code).
bool isChildSubreaper() {
  if (!Platform.isLinux) return false;
  try {
    return _getChildSubreaper();
  } catch (_) {
    return false;
  }
}

/// `prctl(PR_SET_CHILD_SUBREAPER, 1)`: the value travels in the second
/// argument.
int _setChildSubreaper() => _prctl(_prSetChildSubreaper, 1, 0, 0, 0);

/// `prctl(PR_GET_CHILD_SUBREAPER, &result)`: the second argument is the
/// pointer the answer is written through.
bool _getChildSubreaper() {
  final result = calloc<Uint64>(1);
  try {
    final rc = _prctl(_prGetChildSubreaper, result.address, 0, 0, 0);
    return rc == 0 && result.value == 1;
  } finally {
    calloc.free(result);
  }
}

int _prctl(int option, int arg2, int arg3, int arg4, int arg5) {
  final prctl =
      DynamicLibrary.process().lookupFunction<_PrctlC, _PrctlDart>('prctl');
  return prctl(option, arg2, arg3, arg4, arg5);
}

/// Start once after the launcher dispatch. EOF on tina's private pipe
/// releases the reader even if tina exits abruptly. Ignore terminal
/// interrupts so Ctrl-C cannot disable reaping during the next idle gap.
Future<Future<void> Function()> startOrphanReaper({
  bool? linux,
  bool Function() enable = becomeChildSubreaper,
  void Function(String)? notice,
}) async {
  Future<void> noop() async {}
  if (!(linux ?? Platform.isLinux)) return noop;
  final report = notice ?? stderr.writeln;
  if (!enable()) {
    report('tina: Linux child subreaper setup failed. Orphaned commands '
        'may leave zombies until the system reaps them.');
    return noop;
  }

  var closing = false;
  Process? reader;
  void disable() {
    try {
      _prctl(_prSetChildSubreaper, 0, 0, 0, 0);
    } catch (_) {
      report('tina: could not release child subreaper status.');
    }
  }

  Future<void> track() async {
    try {
      final child = await Process.start('/bin/sh',
          ['-c', 'trap "" INT QUIT HUP; read -r unused'],
          includeParentEnvironment: false);
      reader = child;
      unawaited(child.stdout.drain<void>());
      unawaited(child.stderr.drain<void>());
      if (closing) {
        await child.stdin.close();
        return;
      }
      unawaited(child.exitCode.then((_) async {
        if (closing) return;
        reader = null;
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (!closing) await track();
      }));
    } on ProcessException catch (error) {
      disable();
      report('tina: cannot keep the Linux child waiter active ($error). '
          'Idle orphan reaping is unavailable.');
    }
  }

  await track();
  return () async {
    closing = true;
    disable();
    final child = reader;
    if (child != null) {
      await child.stdin.close();
      await child.exitCode;
    }
  };
}
