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
/// The fix is one call, Linux only (macOS reaps orphans in launchd; no
/// other platform runs the trampoline): tina becomes a child subreaper
/// (`prctl(PR_SET_CHILD_SUBREAPER)`), so the orphans of its own tree
/// come to tina instead of PID 1 — and the VM's SIGCHLD handling reaps
/// them as they die. Verified by probe: with the attribute set, an
/// orphaned `sleep` shows `ppid == tina` and its command's session, and
/// its `/proc` entry is gone the moment it exits, with no `waitpid`
/// from tina anywhere.
///
/// Why there is deliberately no reaper thread here — the second thing the
/// probe showed. The VM reaps its own children BY PID on SIGCHLD and, if
/// it finds one already reaped, aborts the whole process
/// (`process_linux.cc`: "Wait for process exit failed: ECHILD" is an
/// assert). A `waitpid(-1, WNOHANG)` loop in tina would race the VM for
/// every running command and lose the process when it won. Nothing here
/// signals a process either: no pkill, no killall.
library;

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
