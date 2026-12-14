#!/usr/bin/env python3
"""Launch `tina --configure` on a PTY and report whether the settings panel
rendered or the process crashed.

Usage: python3 tool/ci/configure_probe.py <binary>

The fastest local discriminator for the v0.10.29 release crash: the Dart
3.12.2 AOT snapshot segfaulted on entry to the settings panel (the first
`_SettingsBrowser._reload()` → `ConfigSettingsManagement.get:plugins`),
before any key was read. `engine2 --quick` catches it too, but this probe
is a ~1 second check to compare two SDK builds of the same sources.

Exit 0 = the panel rendered (saw the search prompt); exit 1 = crash or no
render (prints the crash signature lines when present).
"""
import os
import pty
import fcntl
import select
import struct
import subprocess
import sys
import tempfile
import termios
import time


def main():
    if len(sys.argv) != 2:
        print(__doc__)
        return 2
    binary = os.path.abspath(sys.argv[1])
    repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    root = tempfile.mkdtemp(prefix='tina-configure-probe-')
    config = os.path.join(root, 'config')
    env = {'PATH': os.environ.get('PATH', '/usr/bin:/bin'),
           'HOME': root, 'TERM': 'xterm-256color', 'LANG': 'en_US.UTF-8'}
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack('HHHH', 10, 80, 0, 0))
    proc = subprocess.Popen(
        [binary, '--backend', 'ansi', '--configure', '--config', config],
        cwd=repo, env=env, stdin=slave, stdout=slave, stderr=slave,
        start_new_session=True)
    os.close(slave)
    output = bytearray()
    deadline = time.monotonic() + 6
    crashed = False
    while time.monotonic() < deadline:
        if not select.select([master], [], [], 0.1)[0]:
            if proc.poll() is not None:
                break
            continue
        try:
            chunk = os.read(master, 65536)
        except OSError:
            break
        if not chunk:
            break
        output.extend(chunk)
        if b'===== CRASH =====' in output:
            crashed = True
            time.sleep(0.3)
            break
        if b'Settings' in output and b'Type to search' in output:
            break
    if proc.poll() is None:
        proc.kill()
    proc.wait()
    os.close(master)
    text = output.decode(errors='replace')
    if crashed or 'Segmentation fault' in text:
        print('CRASH')
        for line in text.splitlines():
            if ('si_addr' in line or 'si_code' in line
                    or '[Optimized]' in line or 'version=' in line):
                print('  ' + line.strip())
        return 1
    if 'Type to search' in text or 'Settings' in text:
        print('OK: settings panel rendered')
        return 0
    print('NO RENDER; tail:')
    print(text[-2000:].replace('\x1b', 'ESC'))
    return 1


if __name__ == '__main__':
    sys.exit(main())
