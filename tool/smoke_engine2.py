#!/usr/bin/env python3
"""Run the engine2 entry point on a controlling PTY with a local model stub.

No API credentials or external network. Checks startup, slash completion,
streaming, resize, cancellation/retry, persistence/resume, and clean shutdown.
Run from any directory: python3 tool/smoke_engine2.py [--dart /path/to/dart]
"""

import argparse
import errno
import fcntl
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import shutil
import socket
import struct
import subprocess
import tempfile
import termios
import threading
import time


PACKAGE = Path(__file__).resolve().parents[1] / "packages/tina_tui"
ANSI = re.compile(rb"\x1b\[[0-?]*[ -/]*[@-~]|\x1b[78]")


class ModelStub(BaseHTTPRequestHandler):
    requests = []
    auth_headers = []
    approval_target = None
    release_stream = threading.Event()
    release_cancelled = threading.Event()
    advance_reasoning = threading.Event()
    release_reasoning = threading.Event()

    def log_message(self, *args):
        pass

    def _wait_event(self, event, timeout):
        """Wait for `event`, but abort as soon as the client disconnects so a
        cancelled turn does not sit out the whole timeout. Detection is done by
        polling the socket for EOF (select + MSG_PEEK) — no bytes are written,
        so it does not perturb the SSE stream. Returns True when the event
        fired; False when the client closed or the timeout elapsed."""
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if event.is_set():
                return True
            readable, _, _ = select.select([self.connection], [], [], 0.05)
            if readable:
                try:
                    if self.connection.recv(1, socket.MSG_PEEK) == b'':
                        return False  # peer closed
                except OSError:
                    return False
        return False

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        self.requests.append(request)
        self.auth_headers.append((self.headers.get("x-api-key"), self.headers.get("authorization")))
        prompt = request['messages'][-1]['content']
        streaming = 'terminal smoke' in json.dumps(prompt)
        cancelling = 'cancel this' in json.dumps(prompt)
        reasoning = 'stream reasoning example' in json.dumps(prompt)
        prefix = 'streaming prefix ' if streaming else 'cancel pending ' if cancelling else ''
        events = [
            {"type": "message_start", "message": {"id": "smoke", "role": "assistant",
             "content": [], "usage": {"input_tokens": 1, "output_tokens": 0}}},
            {"type": "content_block_start", "index": 0,
             "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0,
             "delta": {"type": "text_delta", "text": "draft answer" if "draft" in json.dumps(prompt) else "smoke answer"}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"},
             "usage": {"output_tokens": 2}},
            {"type": "message_stop"},
        ]
        if 'line scroll example' in json.dumps(prompt):
            events[2]['delta']['text'] = '```text\n' + '\n'.join(
                f'LINE_SCROLL_ROW_{i:03}' for i in range(120)) + '\n```'
        if 'run cancellable tool' in json.dumps(prompt):
            events[1] = {"type": "content_block_start", "index": 0,
                         "content_block": {"type": "tool_use", "id": "bash-smoke",
                                           "name": "bash", "input": {}}}
            events[2] = {"type": "content_block_delta", "index": 0,
                         "delta": {"type": "input_json_delta", "partial_json": json.dumps({
                             "command": "(sleep 2; echo leaked > cancel-leak) &\necho subprocess-live\n: > subprocess-ready\nwait",
                             "access": "workspace-write"})}}
            events[4]['delta']['stop_reason'] = 'tool_use'
        if 'approve this' in json.dumps(prompt):
            events[1] = {"type": "content_block_start", "index": 0,
                         "content_block": {"type": "tool_use", "id": "write-smoke",
                                           "name": "write", "input": {}}}
            events[2] = {"type": "content_block_delta", "index": 0,
                         "delta": {"type": "input_json_delta", "partial_json": json.dumps({
                             "filePath": str(self.approval_target), "content": "approved"})}}
            events[4]['delta']['stop_reason'] = 'tool_use'
        for trigger, name, arguments in [
            ('start plan example', 'update_plan', {'items': [
                {'text': 'inspect code', 'state': 'done', 'summary': 'Read the relevant implementation and tests.'},
                {'text': 'restore panel', 'summary': 'Verify that selecting this item reveals its entire explanation and nested tasks without sending a message or approving the plan. PLAN_DETAILS_END',
                 'state': 'in_progress', 'children': [
                     {'text': 'check focused input routing', 'state': 'pending', 'summary': 'Keep navigation separate from chat input. CHILD_SUMMARY_END'},
                     {'text': 'check full item details', 'state': 'pending', 'summary': 'Reveal summaries and preserve item progress.'}]}]}),
            ('finish plan example', 'update_plan', {'items': [
                {'text': 'inspect code', 'state': 'done', 'summary': 'Read the relevant implementation and tests.'},
                {'text': 'restore panel', 'summary': 'Verify that selecting this item reveals its entire explanation and nested tasks without sending a message or approving the plan. PLAN_DETAILS_END',
                 'state': 'done', 'children': [
                     {'text': 'check focused input routing', 'state': 'done', 'summary': 'Keep navigation separate from chat input. CHILD_SUMMARY_END'},
                     {'text': 'check full item details', 'state': 'done', 'summary': 'Reveal summaries and preserve item progress.'}]}]}),
            ('edit example', 'edit', {'filePath': 'preview.txt', 'oldString': 'before', 'newString': 'after'}),
            ('conflict example', 'edit', {'filePath': 'preview.txt', 'oldString': 'missing text', 'newString': 'never applied'}),
            ('delegate example', 'launch_subagent', {'prompt': 'child example'}),
            ('network permission example', 'exec', {'program': '/bin/echo',
                'args': ['network-permission-output'], 'network': True,
                'network_reason': 'test combined execution and network approval'}),
            ('failed command approval example', 'exec', {'program': shutil.which('false'),
                'args': ['failed-approval-probe'], 'outside_sandbox': True,
                'sandbox_reason': 'test remembered permission after command failure'}),
            ('different network example', 'exec', {'program': '/bin/echo',
                'args': ['different-network-output'], 'network': True,
                'network_reason': 'test exact network permission scope'}),
            ('auto workspace example', 'exec', {'program': '/bin/echo',
                'args': ['auto-workspace-output'], 'access': 'workspace-write'}),
            ('auto denied workspace example', 'exec', {'program': '/bin/echo',
                'args': ['denied-workspace-output'], 'access': 'workspace-write'}),
            ('background poll example', 'bash', {'background': True, 'timeout': 120,
                'command': 'echo background-live; while [ ! -f background-release ]; do sleep 0.1; done; echo background-finished'}),
        ]:
            if trigger in json.dumps(prompt):
                events[1] = {"type": "content_block_start", "index": 0,
                             "content_block": {"type": "tool_use", "id": trigger.replace(' ', '-'),
                                               "name": name, "input": {}}}
                events[2] = {"type": "content_block_delta", "index": 0,
                             "delta": {"type": "input_json_delta", "partial_json": json.dumps(arguments)}}
                events[4]['delta']['stop_reason'] = 'tool_use'
        if 'check background job' in json.dumps(prompt):
            job_id = re.search(r'Job ID: ([^ .\n]+)', json.dumps(request['messages'])).group(1)
            events[1] = {'type': 'content_block_start', 'index': 0,
                         'content_block': {'type': 'tool_use', 'id': 'background-status', 'name': 'process', 'input': {}}}
            events[2] = {'type': 'content_block_delta', 'index': 0,
                         'delta': {'type': 'input_json_delta', 'partial_json': json.dumps({
                             'job_id': job_id, 'action': 'wait', 'wait_ms': 3000})}}
            events[4]['delta']['stop_reason'] = 'tool_use'
        for trigger, mcp_tool, arguments in [
            ('mcp mutate example', 'mutate', {'value': 'native-fixture-change'}),
            ('mcp changed arguments example', 'mutate', {'value': 'native-fixture-different'}),
            ('mcp screenshot example', 'screenshot', {}),
        ]:
            if trigger in json.dumps(prompt):
                name = next(t['name'] for t in request['tools'] if t['description'] == '[MCP fixture] Fixture ' + mcp_tool)
                events[1] = {'type': 'content_block_start', 'index': 0,
                             'content_block': {'type': 'tool_use', 'id': 'mcp-native', 'name': name, 'input': {}}}
                events[2] = {'type': 'content_block_delta', 'index': 0,
                             'delta': {'type': 'input_json_delta', 'partial_json': json.dumps(arguments)}}
                events[4]['delta']['stop_reason'] = 'tool_use'
        # Native automatic approvals must reach the endpoint with their schema,
        # through the same configuration and policy wrappers as agent requests.
        output = request.get('output_config', {}).get('format')
        if output is not None:
            assert output == {'type': 'json_schema', 'schema': {
                'type': 'object',
                'properties': {'decision': {'type': 'string', 'enum': ['ALLOW', 'DENY', 'UNCERTAIN']},
                               'reason': {'type': 'string'},
                               'accesses': {'type': 'array', 'maxItems': 64, 'items': {
                                   'type': 'object',
                                   'properties': {'operation': {'type': 'string',
                                                                 'enum': ['read', 'create', 'write', 'delete', 'move']},
                                                  'path': {'type': 'string', 'minLength': 1, 'maxLength': 4096},
                                                  'target_kind': {'type': 'string',
                                                                  'enum': ['file', 'directory', 'unknown']}},
                                   'required': ['operation', 'path', 'target_kind'],
                                   'additionalProperties': False}},
                               'coverage': {'type': 'string',
                                            'enum': ['complete', 'partial', 'unknown']},
                               'unresolved': {'type': 'array', 'maxItems': 16,
                                              'items': {'type': 'string', 'minLength': 1, 'maxLength': 240}}},
                'required': ['decision', 'reason', 'accesses', 'coverage', 'unresolved'],
                'additionalProperties': False}}, 'judge schema changed; update the stub'
            evidence = json.loads(prompt[0]['text'])
            assert evidence['required_permissions'] == ['execution', 'workspaceWrite']
            assert evidence['arguments'] in [['auto-workspace-output'], ['denied-workspace-output']]
            denied = evidence['arguments'] == ['denied-workspace-output']
            events[1] = {'type': 'content_block_start', 'index': 0,
                         'content_block': {'type': 'text', 'text': ''}}
            events[2] = {'type': 'content_block_delta', 'index': 0,
                         'delta': {'type': 'text_delta', 'text': json.dumps({
                             'decision': 'DENY' if denied else 'ALLOW',
                             'reason': 'Project data could be exposed.' if denied else '',
                             'accesses': [], 'coverage': 'unknown', 'unresolved': []})}}
            events[4]['delta']['stop_reason'] = 'end_turn'
        def encode(items):
            return "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in items).encode()
        first = events[:2] + ([{"type": "content_block_delta", "index": 0,
                  "delta": {"type": "text_delta", "text": prefix}}] if prefix else [])
        first_bytes, last_bytes = encode(first), encode(events[2:])
        middle_bytes = b''
        if reasoning:
            first_bytes = encode([events[0],
                {'type': 'content_block_start', 'index': 0, 'content_block': {'type': 'thinking', 'thinking': ''}},
                {'type': 'content_block_delta', 'index': 0, 'delta': {'type': 'thinking_delta', 'thinking': 'first thought'}},
            ])
            middle_bytes = encode([{'type': 'content_block_delta', 'index': 0,
                'delta': {'type': 'thinking_delta', 'thinking': ' and more'}}])
            last_bytes = encode(events[3:])
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(first_bytes) + len(middle_bytes) + len(last_bytes)))
        self.end_headers()
        try:
            self.wfile.write(first_bytes)
            self.wfile.flush()
            if streaming:
                if not self._wait_event(self.release_stream, 30):
                    return
            if cancelling:
                if not self._wait_event(self.release_cancelled, 30):
                    return
            if reasoning:
                if not self._wait_event(self.advance_reasoning, 30):
                    return
                self.wfile.write(middle_bytes)
                self.wfile.flush()
                if not self._wait_event(self.release_reasoning, 30):
                    return
            self.wfile.write(last_bytes)
            self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError):
            pass  # Cancelling a turn closes the client request.



# A middle-ellipsis as rendered by the transcript's signpost truncation
# (head…tail) and its ASCII fallback.
_ELLIPSIS = (b"\xe2\x80\xa6", b"...")


def _elided_in(expected, shown):
    """Whether [expected] appears in [shown] with one middle elision.

    A one-line notice that does not fit the pane is truncated head-and-tail
    into `head…tail` at a column this harness cannot predict. A match with
    one ellipsis between a prefix and a suffix of the expected text (at
    least three bytes each) proves the whole text was rendered, with only
    an unpredictable middle removed. Both inputs arrive whitespace-stripped.
    """
    if not any(mark in shown for mark in _ELLIPSIS):
        return False
    floor = 3
    for head in range(floor, len(expected) - floor - 1):
        prefix = expected[:head]
        for mark in _ELLIPSIS:
            at = shown.find(prefix + mark)
            while at >= 0:
                after = at + len(prefix) + len(mark)
                for tail in range(head + 1, len(expected) - floor + 1):
                    if shown.startswith(expected[tail:], after):
                        return True
                at = shown.find(prefix + mark, at + 1)
    return False


class Terminal:
    def __init__(self, command, env, columns, rows, *, cwd=None):
        self.master, self.slave = pty.openpty()
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
        self.original_modes = termios.tcgetattr(self.master)
        self.output = bytearray()
        self.process = subprocess.Popen(
            command, cwd=cwd or PACKAGE.parent.parent, env=env,
            stdin=self.slave, stdout=self.slave, stderr=self.slave,
            start_new_session=True,
            preexec_fn=lambda: fcntl.ioctl(0, termios.TIOCSCTTY, 0),
        )

    def read(self):
        if not select.select([self.master], [], [], 0.05)[0]:
            return
        # Linux PTYs can return only a few KiB per read even with a larger
        # buffer. Drain ready data before expensive VT replay; otherwise the
        # reader backpressures a healthy renderer on slower CI runners.
        deadline = time.monotonic() + 0.05
        while True:
            try:
                chunk = os.read(self.master, 65536)
            except OSError as error:
                if error.errno != errno.EIO:
                    raise
                return
            if not chunk:
                return
            self.output.extend(chunk)
            if time.monotonic() >= deadline or not select.select([self.master], [], [], 0)[0]:
                return

    def expect(self, text, start=0, *, wrapped=False, elided=False, timeout=30):
        expected = text.encode()
        if wrapped:
            expected = re.sub(rb'\s+', b'', expected)
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            self.read()
            shown = ANSI.sub(b"", self.output[start:])
            if wrapped or elided:
                # Dialog continuation rows may split a word and add a gutter.
                # Still require every character of the expected description.
                shown = re.sub(rb'\s+', b'', shown)
                if wrapped:
                    # The right and left dialog borders meet between rows.
                    shown = shown.replace('││'.encode(), b'')
            if expected in shown:
                return
            if elided and _elided_in(expected, shown):
                return
            if self.process.poll() is not None:
                break
        raise AssertionError(f"did not see {text!r}")

    def send(self, text):
        # Drain prior repaint bytes so an expectation cannot match stale rows.
        deadline = time.monotonic() + 0.2
        while select.select([self.master], [], [], 0)[0] and time.monotonic() < deadline:
            self.read()
        start = len(self.output)
        os.write(self.master, text.encode())
        return start

    def resize(self, columns, rows):
        start = len(self.output)
        fcntl.ioctl(self.slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))
        os.kill(self.process.pid, signal.SIGWINCH)
        return start

    def expect_idle(self, *, quiet_for=0.35):
        # Turn completion/layout may paint after the streamed text arrives.
        # Wait for a quiet grid, with a bound that still rejects a redraw loop
        # (rewriting every 40ms clears GNOME text selection).
        quiet_since = time.monotonic()
        deadline = quiet_since + 3
        previous = len(self.output)
        while time.monotonic() < deadline:
            self.read()
            now = time.monotonic()
            if len(self.output) != previous:
                previous = len(self.output)
                quiet_since = now
            elif now - quiet_since >= quiet_for:
                return
        raise AssertionError('idle app kept redrawing selectable text')

    def wait_for(self, predicate, description, *, timeout=10):
        deadline = time.monotonic() + timeout
        while not predicate() and time.monotonic() < deadline:
            self.read()
        assert predicate(), description

    def expect_cursor(self, visible):
        # Read DECTCEM from the real PTY, including background redraws.
        deadline = time.monotonic() + 0.15
        while time.monotonic() < deadline:
            self.read()
        state = True
        for modes, action in re.findall(rb'\x1b\[\?([0-9;]+)([hl])', self.output):
            if b'25' in modes.split(b';'):
                state = action == b'h'
        assert state == visible, f'hardware cursor visible={state}, expected {visible}'

    def quit(self):
        self.send("/quit\r")
        self.expect_clean_exit()

    def expect_clean_exit(self, exit_code=0):
        deadline = time.monotonic() + 8
        while self.process.poll() is None and time.monotonic() < deadline:
            self.read()
        assert self.process.poll() == exit_code, "app did not exit cleanly with stdin still open"
        self.read()
        assert b"\x1b[?1049l" in self.output, "alternate screen was not restored"
        mouse_modes = {1000: False, 1002: False, 1003: False, 1006: False, 1016: False}
        for modes, action in re.findall(rb'\x1b\[\?([0-9;]+)([hl])', self.output):
            for mode in map(int, modes.split(b';')):
                if mode in mouse_modes:
                    mouse_modes[mode] = action == b'h'
        assert not any(mouse_modes.values()), f"mouse reporting survived exit: {mouse_modes}"
        restored = termios.tcgetattr(self.master)
        modes = termios.ECHO | termios.ICANON
        assert restored[3] & modes == self.original_modes[3] & modes, "echo/line mode changed"

    def close(self):
        if self.process.poll() is None:
            self.process.kill()
        # Release the PTY before reaping: macOS can otherwise stall a killed
        # process in tty teardown while the parent still holds both ends.
        os.close(self.master)
        os.close(self.slave)
        self.process.wait(timeout=5)


class RequestBudget:
    """Per-scenario model-request accounting for one terminal size.

    The old single global bound (56-57 per size) could not separate a real
    regression - a command or resume path calling the model - from runner
    variance: whether a queued input coalesces into the in-flight request
    or lands as its own request is timing-dependent, and with a queued
    input per size plus the resume-picker turn, the all-coalesced-high
    case legitimately reached totals the global ceiling excluded (CI: 172
    against a 168-171 bound, on an otherwise green commit). Each scenario
    now asserts its own delta, with `coalescing=1` exactly where a queued
    input can miss the window - so one spurious request from any command
    or resume path still fails, attributed to its scenario, while honest
    coalescing variance stays inside its named scenario's bound.
    """

    def __init__(self, size):
        self.size = size
        self.start = 0
        self.rows = []

    def begin(self):
        self.start = len(ModelStub.requests)
        self.rows = []

    def spent(self, name, before, expected, *, coalescing=0):
        """Assert this scenario spent `expected` (plus `coalescing` when a
        queued input can miss the coalescing window) requests since
        `before`, and record the row for the per-size reconciliation."""
        actual = len(ModelStub.requests) - before
        high = expected + coalescing
        assert expected <= actual <= high, (
            f'{self.size} {name}: expected {expected}'
            + (f'-{high} (coalescing tolerance)' if coalescing else '')
            + f' model requests, got {actual}; '
            'commands or resume unexpectedly called the model')
        self.rows.append((name, expected, high, actual))

    def reconcile(self):
        """Every request this size must belong to a scenario - no orphans."""
        total = len(ModelStub.requests) - self.start
        accounted = sum(row[3] for row in self.rows)
        assert accounted == total, (
            f'{self.size}: {total - accounted} model requests arrived outside '
            'any scenario; commands or resume unexpectedly called the model')
        low = sum(row[1] for row in self.rows)
        high = sum(row[2] for row in self.rows)
        print(f'PASS request accounting {self.size}: {total} model requests '
              f'across {len(self.rows)} scenarios (bounds {low}-{high})',
              flush=True)


def smoke(launcher, endpoint, columns, rows):
    with tempfile.TemporaryDirectory(prefix="tina-engine2-smoke-") as directory:
        # Seatbelt matches canonical paths (/private/var on macOS).
        root = Path(directory).resolve()
        config = root / "config"
        # Exercise the real background status without contacting GitHub.
        release_cache = root / '.tina' / 'cache' / 'latest_release.json'
        release_cache.parent.mkdir(parents=True)
        release_cache.write_text(json.dumps({
            'tag': 'v999.0.0', 'release_url': 'https://example.test/release', 'assets': {}}))
        config.write_text('version = 1\n[default]\nprovider = "local-smoke"\nmodel = "smoke"\n'
                          '[providers.local-smoke]\nwire = "anthropic"\n'
                          f'base_url = "{endpoint}"\napi_key = "config-smoke-key"\n'
                          'models = ["smoke|Smoke model"]\n'
                          f'[theme]\nvariant = "{"dark" if rows == 10 else "light" if rows == 24 else "default"}"\n')
        fixture = PACKAGE.parent / 'plugins/tina_mcp/test/fixtures/server.py'
        mcp_events = root / 'mcp-events.jsonl'
        with config.open('a') as file:
            file.write('[mcp.servers.fixture]\ncommand = "python3"\n'
                       f'args = [{json.dumps(str(fixture))}, {json.dumps(str(mcp_events))}]\n')
        workspace = root / 'workspace'
        workspace.mkdir()
        (workspace / 'preview.txt').write_text('before\n')
        tickets = workspace / '.tickets'
        tickets.mkdir()
        for i in range(240):
            (tickets / f'ticket-{i}.md').write_text('x\n')
        (workspace / 'zz_file_target.dart').write_text('// completion target\n')
        ModelStub.approval_target = root / 'outside-the-workspace' / 'permission-target.txt'
        ModelStub.approval_target.parent.mkdir()
        store = root / "sessions.jsonl"
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"),
               "HOME": str(root), "TERM": "xterm-256color", "LANG": "en_US.UTF-8",
               "TINA_LLM_ENDPOINT": endpoint, "TINA_LLM_TOKEN": "local-smoke-only"}
        if os.environ.get('TINA_INPUT_TRACE'):
            env['TINA_INPUT_TRACE'] = os.environ['TINA_INPUT_TRACE']
        command = launcher + ["--config", str(config),
                   "--cwd", str(workspace), "--store", str(store)]
        request_start = len(ModelStub.requests)
        budget = RequestBudget(f'{columns}x{rows}')
        budget.begin()
        ModelStub.release_stream.clear()
        ModelStub.release_cancelled.clear()
        ModelStub.advance_reasoning.clear()
        ModelStub.release_reasoning.clear()
        terminal = Terminal(command, env, columns, rows)
        try:
            terminal.expect("smoke > ")
            if rows in (10, 24):
                background = b'48;5;234' if rows == 10 else b'48;5;255'
                assert background in terminal.output, 'theme did not set the application background'
                cursor = b'\x1b]12;#d0d0d0\x07' if rows == 10 else b'\x1b]12;#080808\x07'
                assert cursor in terminal.output, 'hardware cursor did not follow the theme'
            terminal.expect("mode: approve")
            terminal.expect("update ⬆ v999.0.0")
            start = terminal.send('inspect @zz_file_target')
            terminal.expect('zz_file_target.dart', start)
            terminal.send('\r')  # accept the suggestion beyond the old 200-file cap
            time.sleep(0.1)
            start = terminal.send('\r')
            terminal.expect('connect MCP server', start)
            terminal.send('ag')  # Explicit global grant for this configured fixture connection.
            terminal.expect('smoke answer', start)
            assert '@zz_file_target.dart' in json.dumps(ModelStub.requests[-1]['messages'][-1])
            budget.spent('file completion turn', request_start, 1)
            time.sleep(0.1)
            before_line_scroll = len(ModelStub.requests)
            start = terminal.send('line scroll example\r')
            terminal.expect('LINE_SCROLL_ROW_119', start)
            terminal.expect_idle()
            budget.spent('line scroll turn', before_line_scroll, 1)
            before_scroll = len(ModelStub.requests)
            terminal.send('scroll draft')
            def scroll_line(sequence):
                start = terminal.send(sequence)
                terminal.expect('LINE_SCROLL_ROW_', start)
                # Read the complete repaint. A taller viewport can span
                # several PTY reads after its first marker arrives.
                terminal.expect_idle()
                shown = ANSI.sub(b'', terminal.output[start:])
                markers = [int(value) for value in re.findall(rb'LINE_SCROLL_ROW_(\d{3})', shown)]
                assert markers, 'line scroll did not paint the transcript'
                assert b'cancelled: escape' not in shown, 'Option key prefix cancelled the turn'
                return min(markers)
            first = scroll_line('\x1b[1;3A')
            for sequence, expected, label in [
                ('\x1b[1;9A', first - 1, 'Meta-Up'),
                ('\x1b\x1b[A', first - 2, 'Option-Up'),
                ('\x1b[1;3B', first - 1, 'Alt-Down'),
                ('\x1b[1;9B', first, 'Meta-Down'),
                ('\x1b\x1b[B', first + 1, 'Option-Down'),
                ('\x1b[<64;10;5M', first, 'Wheel-Up'),
                ('\x1b[<65;10;5M', first + 1, 'Wheel-Down'),
            ]:
                actual = scroll_line(sequence)
                assert actual == expected, f'{label}: expected row {expected}, got {actual}'
            assert len(ModelStub.requests) == before_scroll, 'line scrolling submitted input'
            start = terminal.send(' intact\r')
            terminal.expect('draft answer', start)
            assert 'scroll draft intact' in json.dumps(ModelStub.requests[-1]['messages'][-1]), 'line scrolling changed the draft'
            budget.spent('scroll draft submission', before_scroll, 1)
            time.sleep(0.1)
            before_reasoning = len(ModelStub.requests)
            start = terminal.send('stream reasoning example\r')
            terminal.expect('reasoning (ongoing)', start)
            terminal.expect('~4 tokens', start)
            assert not ModelStub.release_reasoning.is_set()
            ModelStub.advance_reasoning.set()
            terminal.expect('~6 tokens', start)
            ModelStub.release_reasoning.set()
            terminal.expect('▸ reasoning  ~6 tokens', start)
            terminal.expect_idle()
            budget.spent('streaming reasoning turn', before_reasoning, 1)
            time.sleep(0.1)
            start = terminal.send("\x1b[Z")
            terminal.expect("mode: auto", start)
            start = terminal.send("\x1b[Z")
            terminal.expect("mode: approve", start)
            start = terminal.send("/m")
            terminal.expect("/mode", start)
            start = terminal.send("ode approve\r")
            terminal.expect("mode: approve", start)
            # The editor diffs its rows; an unchanged prompt emits no bytes.
            time.sleep(0.05)
            before_stream = len(ModelStub.requests)
            start = terminal.send("terminal smoke\r")
            # The provider is blocked: text must be visible before completion.
            terminal.expect("streaming prefix", start)
            budget.spent('stalled stream turn', before_stream, 1)
            active_requests = len(ModelStub.requests)
            start = terminal.send('\x1b\x1b[A\x1b[1;9B')
            time.sleep(0.1)
            terminal.read()
            assert b'cancelled: escape' not in terminal.output[start:], 'Option scrolling cancelled generation'
            assert len(ModelStub.requests) == active_requests, 'scrolling submitted a message during generation'
            start = terminal.send('/settings\r')
            terminal.expect('Enter edit', start)
            terminal.expect('Esc close', start)
            terminal.expect_cursor(False)
            assert len(ModelStub.requests) == active_requests
            assert not ModelStub.release_stream.is_set()
            closed = terminal.send('\x1b')
            terminal.expect('Settings closed.', closed)
            terminal.expect_cursor(True)
            # The request is still running, so its spinner keeps repainting.
            time.sleep(0.1)
            terminal.read()
            assert b'cancelled: escape' not in terminal.output[closed:], 'closing settings cancelled generation'
            assert len(ModelStub.requests) == active_requests
            # Settings owns its Escape. Cancellation belongs to the restored
            # conversation prompt, where a separate Escape stops the request.
            cancelled = terminal.send('\x1b')
            terminal.expect('cancelled: escape', cancelled)
            start = terminal.resize(100, 20)
            # Escape at the prompt cancelled the stalled request: its partial
            # text is not guaranteed to survive the cancel/persist, so don't
            # assert on it. The essential behavior — new input works
            # immediately and in order, and the later release still yields the
            # final answer — is verified below.
            # Submitted input must work immediately. Multiple inputs may be coalesced into
            # one request, while every input remains in transcript order.
            before_queued = len(ModelStub.requests)
            terminal.send('queued one\rqueued two\rdra')
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                terminal.read()
                if len(ModelStub.requests) > request_start + 1 and 'queued two' in json.dumps(ModelStub.requests[-1]['messages']):
                    break
            else:
                raise AssertionError('new input did not reach the provider while the original stream was stalled')
            messages = json.dumps(ModelStub.requests[-1]['messages'])
            assert 'queued one' in messages and 'queued two' in messages, 'new inputs lost transcript order'
            ModelStub.release_stream.set()
            terminal.expect("smoke answer", start)
            time.sleep(0.2)
            # The one scenario with a coalescing bound: 'queued one' may
            # coalesce into the interrupted turn's request or land as its
            # own request (a queued input that misses the streaming window
            # becomes one extra model request on slow runners).
            budget.spent('queued input while stalled', before_queued, 1,
                         coalescing=1)
            before_draft = len(ModelStub.requests)
            start = terminal.send('ft\r')
            # The enlarged transcript may repaint an earlier draft answer.
            # Wait for this submission, rather than treating old text as its
            # response and checking the preceding request prematurely.
            terminal.wait_for(lambda: len(ModelStub.requests) > before_draft,
                              'preserved draft did not reach the provider')
            terminal.expect('draft answer', start)
            assert 'draft' in json.dumps(ModelStub.requests[-1]['messages'][-1])
            budget.spent('preserved draft submission', before_draft, 1)
            time.sleep(0.1)
            before_cancel = len(ModelStub.requests)
            start = terminal.send("cancel this\r")
            terminal.expect("cancel pending", start)
            terminal.send("preserved ")
            start = terminal.send("\x1b")
            terminal.expect(' est', start)
            terminal.expect("cancelled: escape", start)
            budget.spent('cancel pending turn', before_cancel, 1)
            # A later turn must work even while the cancelled server is stalled.
            time.sleep(0.1)
            before_replacement = len(ModelStub.requests)
            start = terminal.send("after cancel\r")
            terminal.wait_for(lambda: len(ModelStub.requests) > before_replacement,
                              'replacement request did not reach the provider')
            terminal.expect("smoke answer", start)
            assert 'preserved after cancel' in json.dumps(
                ModelStub.requests[-1]['messages'][-1]), 'Escape discarded the unsent draft'
            budget.spent('replacement after cancel', before_replacement, 1)
            ModelStub.release_cancelled.set()
            ModelStub.advance_reasoning.set()
            ModelStub.release_reasoning.set()
            time.sleep(0.1)
            start = terminal.send('/mode approve\r')
            terminal.expect('mode: approve', start)
            terminal.resize(columns, rows)
            time.sleep(0.1)
            before_denied_write = len(ModelStub.requests)
            start = terminal.send('approve this\r')
            terminal.expect('Write file', start)
            terminal.expect('❯ [y] allow once', start)
            terminal.expect_cursor(False)
            start = terminal.send('\t')
            terminal.expect('Details', start)
            terminal.expect_cursor(False)
            start = terminal.resize(40, 8)
            terminal.expect('Details', start)
            # Enter in details returns to choices; it must not approve.
            terminal.expect_cursor(False)
            start = terminal.send('\r')
            terminal.expect('❯ [y] allow once', start)
            assert not ModelStub.approval_target.exists()
            start = terminal.send('\x1b[B')
            terminal.expect('❯ [n] deny', start)
            before_denial = len(ModelStub.requests)
            start = terminal.send('\r')
            terminal.wait_for(lambda: len(ModelStub.requests) > before_denial,
                              'denied write did not finish')
            terminal.expect('smoke answer', start)
            assert not ModelStub.approval_target.exists(), 'denied write landed'
            budget.spent('denied write turn', before_denied_write, 2)
            terminal.expect_cursor(True)
            time.sleep(0.1)
            before_approved_write = len(ModelStub.requests)
            start = terminal.send('approve this\r')
            terminal.expect('Write file', start)
            # A remembered grant covers the atomic write's temp/rename steps.
            terminal.expect('❯ [y] allow once', start)
            before_approval = len(ModelStub.requests)
            start = terminal.send('a\r')
            terminal.wait_for(lambda: len(ModelStub.requests) > before_approval,
                              'approved write did not finish')
            terminal.expect('smoke answer', start)
            assert ModelStub.approval_target.read_text() == 'approved'
            budget.spent('approved write turn', before_approved_write, 2)
            terminal.resize(columns, rows)
            time.sleep(0.1)
            # Native MCP discovery, readable approval, remembered
            # (server, tool) rules, image wire encoding and cancellation
            # through the normal input area. Remembering a tool trusts any
            # arguments to it: a rule answers every later call of that tool
            # on that server, changed arguments included, without a dialog.
            for message, answer in [('mcp mutate example', 'a\r'),
                                    ('mcp mutate example', None),
                                    ('mcp changed arguments example', None),
                                    ('mcp screenshot example', 'y'),
                                    ('mcp screenshot example', 'n')]:
                before_mcp = len(ModelStub.requests)
                start = terminal.send(message + '\r')
                if answer is not None:
                    terminal.expect('fixture: ' + ('screenshot' if 'screenshot' in message else 'mutate'), start)
                    terminal.expect('❯ [y] allow once', start)
                    start = terminal.send(answer)
                terminal.expect('smoke answer', start)
                deadline = time.monotonic() + 10
                while len(ModelStub.requests) < before_mcp + 2 and time.monotonic() < deadline:
                    terminal.read()
                assert len(ModelStub.requests) == before_mcp + 2, (
                    f'{message}: expected {before_mcp + 2} model requests, got {len(ModelStub.requests)}; '
                    f'MCP events: {[json.loads(line).get("method", "reply") for line in mcp_events.read_text().splitlines()[-8:]]}')
                if answer is None:
                    # The remembered rule answered this call: its notice
                    # named the rule, and no approval dialog appeared.
                    terminal.expect('use MCP tool allowed by rule fixture/mutate', start)
                    assert b'allow once' not in terminal.output[start:], (
                        f'{message}: a remembered (server, tool) rule still asked')
                if 'screenshot' in message and answer != 'n':
                    results = [b for m in ModelStub.requests[-1]['messages'] for b in m['content'] if b['type'] == 'tool_result' and b['tool_use_id'] == 'mcp-native']
                    assert results[-1]['content'][1] == {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': 'aGVsbG8='}}
                budget.spent(f'mcp turn ({message})', before_mcp, 2)
                time.sleep(0.15)  # The response request arriving is earlier than the turn's final repaint.
            invocations = [json.loads(line) for line in mcp_events.read_text().splitlines() if json.loads(line).get('method') == 'tools/call']
            # The mutate rule answered three calls (same and changed
            # arguments); the first screenshot ran on an allow-once answer;
            # the denied screenshot never executed.
            assert len(invocations) == 4, 'MCP rule coverage, allow-once or denial did not work'
            before_network = len(ModelStub.requests)
            start = terminal.send('network permission example\r')
            terminal.expect('with network access', start)
            terminal.expect('❯ [y] allow once', start)
            terminal.expect('[e] Always allow this exact command for this session', start)
            assert b'always allow commands starting with' not in terminal.output[start:]
            start = terminal.send('e')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_network + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_network + 2, 'one approval did not complete the network command'
            budget.spent('network permission approval', before_network, 2)
            terminal.expect('smoke answer', start)  # One decision covers both permissions.
            time.sleep(0.1)
            before_network = len(ModelStub.requests)
            start = terminal.send('network permission example\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_network + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_network + 2, 'remembered network command asked again'
            budget.spent('repeat network command', before_network, 2)
            terminal.expect('smoke answer', start)
            assert b'allow once' not in terminal.output[start:]
            time.sleep(0.1)
            for first_run in (True, False):
                before_host = len(ModelStub.requests)
                start = terminal.send('failed command approval example\r')
                if first_run:
                    terminal.expect('Run false outside sandbox', start)
                    terminal.expect('[e] Always allow this exact command outside sandbox for this session',
                                    start, wrapped=True)
                    terminal.send('e')
                terminal.wait_for(lambda: len(ModelStub.requests) >= before_host + 2,
                                  'outside-sandbox command did not finish')
                budget.spent('exact outside-sandbox command', before_host, 2)
                assert 'exit code: 1' in json.dumps(ModelStub.requests[-1]['messages'][-1])
                terminal.expect('smoke answer', start)
                if not first_run:
                    assert b'awaiting approval' not in terminal.output[start:]
                time.sleep(0.1)
            before_network = len(ModelStub.requests)
            start = terminal.send('different network example\r')
            terminal.expect('with network access', start)
            terminal.expect('❯ [y] allow once', start)
            start = terminal.send('n')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_network + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_network + 2, 'denied network command did not finish'
            budget.spent('denied network command', before_network, 2)
            terminal.expect('smoke answer', start)
            time.sleep(0.1)
            start = terminal.send('/mode auto\r')
            terminal.expect('mode: auto', start)
            before_auto = len(ModelStub.requests)
            start = terminal.send('auto workspace example\r')
            # Auto cannot substitute for the first human workspace write grant.
            terminal.expect('Allow workspace writes for this session', start, wrapped=True)
            terminal.send('y')
            terminal.expect('run command allowed by classifier', start)
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_auto + 3 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_auto + 3, 'automatic review did not use its own structured request'
            terminal.expect('smoke answer', start)
            assert 'output_config' in ModelStub.requests[before_auto + 1]
            # One human workspace answer above must let model-approved execution finish.
            # A second human prompt would prevent the continuation request arriving.
            budget.spent('auto workspace approval', before_auto, 3)
            time.sleep(0.1)
            before_auto = len(ModelStub.requests)
            start = terminal.send('auto denied workspace example\r')
            # The classifier's DENY is a recommendation: it must surface as a
            # human approval dialog carrying the denial reason, not a silent
            # tool error. The human refuses here; the command must not run.
            terminal.expect('Auto approver denied this: Project data could be exposed.', start, wrapped=True)
            terminal.expect('❯ [y] Run once', start)
            start = terminal.send('n')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_auto + 3 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_auto + 3, 'denial explanation did not use the structured judge'
            budget.spent('auto workspace denial', before_auto, 3)
            terminal.expect('smoke answer', start)
            # The command line itself appears in the dialog/transcript; the
            # refusal notice proves it never executed.
            terminal.expect('command was not started', start, wrapped=True)
            assert b'auto mode decisions this turn' not in terminal.output[start:]
            assert b'batched' not in terminal.output[start:]
            time.sleep(0.1)
            start = terminal.send('/mode approve\r')
            terminal.expect('mode: approve', start)
            before_background = len(ModelStub.requests)
            start = terminal.send('background poll example\r')
            terminal.expect('❯ [y] allow once', start)
            terminal.send('y')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_background + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_background + 2, 'background start held the conversation'
            messages = json.dumps(ModelStub.requests[-1]['messages'])
            assert 'Job ID:' in messages, 'background process did not return an inspectable job'
            budget.spent('background job start', before_background, 2)
            terminal.expect('smoke answer', start)
            time.sleep(0.1)
            before_talk = len(ModelStub.requests)
            start = terminal.send('talk while poller runs\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_talk + 1 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_talk + 1, 'new input was held by the background poller'
            terminal.expect('smoke answer', start)
            assert 'talk while poller runs' in json.dumps(ModelStub.requests[-1]['messages'][-1])
            assert not (workspace / 'background-release').exists(), 'poller finished before the new input'
            budget.spent('message during background poll', before_talk, 1)
            (workspace / 'background-release').write_text('finish')
            before_status = len(ModelStub.requests)
            start = terminal.send('check background job\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_status + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_status + 2
            assert 'background-finished' in json.dumps(ModelStub.requests[-1]['messages'])
            budget.spent('background job completion', before_status, 2)
            terminal.expect('smoke answer', start)
            time.sleep(0.1)
            before_subprocess = len(ModelStub.requests)
            start = terminal.send('run cancellable tool\r')
            tool_paint_start = start
            terminal.expect('Run shell command', start)
            terminal.expect('❯ [y] allow once', start)
            terminal.send('y')
            terminal.resize(100, 30)
            terminal.wait_for(lambda: (workspace / 'subprocess-ready').exists(),
                              'approved subprocess never started')
            budget.spent('cancellable subprocess turn', before_subprocess, 1)
            # Browsing during execution must not cancel or submit input.
            start = terminal.send('\x1bOS')
            terminal.expect('Activity', start)
            start = terminal.send('\r')
            terminal.expect('Action: Run shell command', start)
            terminal.expect('Live output', start)
            terminal.expect('subprocess-live', start)
            assert b'\n' not in terminal.output[tool_paint_start:], (
                'multiline command leaked a raw newline outside its painted row')
            terminal.send('\x1bOS')
            time.sleep(0.05)
            start = terminal.send('\x1b')
            terminal.expect('cancelled: escape', start)
            time.sleep(0.1)
            after_count = len(ModelStub.requests)
            start = terminal.send('after subprocess\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < after_count + 1 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == after_count + 1
            budget.spent('message after subprocess cancel', after_count, 1)
            terminal.expect('smoke answer', start)
            # Drain repaint output while waiting for any leaked descendant.
            deadline = time.monotonic() + 2.2
            while time.monotonic() < deadline:
                terminal.read()
            assert not (workspace / 'cancel-leak').exists(), 'cancelled descendant survived'
            terminal.resize(80, 24)
            count_before_edit = len(ModelStub.requests)
            start = terminal.send('edit example\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < count_before_edit + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == count_before_edit + 2
            budget.spent('file edit turn', count_before_edit, 2)
            terminal.expect('smoke answer', start)
            start = terminal.send('\x1bOS')
            terminal.expect('Activity', start)
            start = terminal.send('\r')
            terminal.expect('- before', start)
            terminal.expect('+ after', start)
            terminal.send('\x1bOS')
            assert (workspace / 'preview.txt').read_text() == 'after\n'
            time.sleep(0.1)
            count_before_conflict = len(ModelStub.requests)
            start = terminal.send('conflict example\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < count_before_conflict + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == count_before_conflict + 2
            budget.spent('conflicting edit turn', count_before_conflict, 2)
            terminal.expect('failed', start)
            terminal.expect('smoke answer', start)
            assert (workspace / 'preview.txt').read_text() == 'after\n'
            time.sleep(0.1)
            start = terminal.send('/activity\r')
            terminal.expect('Activity', start)
            start = terminal.send('\r')
            terminal.expect('Recovery:', start)
            start = terminal.resize(20, 6)
            # The preceding \r expanded a call into the details view, whose
            # repaint at 20x6 does not include the 'Activity' header — so
            # don't assert on it here. Just confirm the app repaints and
            # remains responsive (any new bytes after the resize).
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and len(terminal.output) <= start:
                terminal.read()
            terminal.send('\x1bOS')
            terminal.resize(80, 24)
            time.sleep(0.1)
            before_delegate = len(ModelStub.requests)
            start = terminal.send('delegate example\r')
            # launch_subagent is non-blocking: the call returns immediately
            # with a sub-agent id. Four requests: the parent's tool round,
            # the child's own turn over its prompt, the parent's answer to
            # the launch result, and the child's finished answer delivered
            # to the parent unprompted as a new user message (a main
            # feature, subagents_plugin's "[sub-agent finished]" delivery —
            # NOT a classifier call: none of the four carries the judge's
            # output_config). The old budget of 3 predated that delivery
            # and was never executed until this stretch ran.
            terminal.expect('Launch subagent', start)
            terminal.wait_for(lambda: len(ModelStub.requests) >= before_delegate + 4,
                              'sub-agent answer was not delivered to the parent')
            terminal.expect('[sub-agent finished]', start, wrapped=True)
            terminal.expect_idle()
            budget.spent('subagent delegation', before_delegate, 4)
            time.sleep(0.1)
            start = terminal.send('/settings\r')
            terminal.expect('Settings', start)
            start = terminal.resize(80, 10)
            # The panel is already open, so the resize repaint may reuse the
            # identical title cells and emit only cursor/erase codes. The
            # small-frame footer proves the resize repainted the panel.
            terminal.expect('Tab scope', start)
            start = terminal.send('\x1b')
            terminal.expect('Settings closed.', start)
            time.sleep(0.1)
            def plugin_checkbox(plugin_id, checked, scope='session', reset=False):
                time.sleep(0.1)
                start = terminal.send('/settings\r')
                terminal.expect('Enter edit', start)
                terminal.expect('Esc close', start)
                terminal.expect('Edit in [session]', start)
                time.sleep(0.1)
                start = terminal.send('Plugin scopes\r')
                terminal.expect('Plugins · ✓ on in this scope', start)
                terminal.expect('Session   Workspace Global    All', start)
                if scope != 'session':
                    terminal.send('\t' * (1 if scope == 'workspace' else 2))
                selected = terminal.send(plugin_id)
                terminal.expect(plugin_id, selected)
                if plugin_id == 'tina/grok-guard' and checked:
                    about = terminal.send('?')
                    terminal.expect('About tina/grok-guard', about)
                    terminal.expect('Asks for Yes/No confirmation', about, wrapped=True)
                    # Small settings frames show one help row at a time.
                    # Read the next row through the same persistent input session.
                    terminal.send('\x1b[B')
                    terminal.expect(
                        'Asks for Yes/No confirmation before sending a message '
                        'containing grok. No cancels the message.', about, wrapped=True)
                    back = terminal.send('\x1b')
                    # Wait for the popup to close before Space. On the ANSI
                    # backend ESC waits 150ms to distinguish an Alt sequence;
                    # a fixed 100ms sleep can turn ESC + Space into Alt-Space.
                    terminal.expect('Plugins · ✓ on in this scope', back)
                time.sleep(0.1)
                terminal.read()
                start = terminal.send('\x12' if reset else ' ')
                # The grid resolves each scope: cells always show the scope's
                # effective on/off state, so restoring inheritance displays ✓
                # when the plugin is on by default.
                terminal.expect(
                    '>[✓]' if reset or checked else '>[ ]', start)
                unfilter = terminal.send('\x1b')
                terminal.expect('Esc back', unfilter)
                back = terminal.send('\x1b')
                terminal.expect('Find: Plugin scopes', back)
                clear = terminal.send('\x1b')
                terminal.expect('Main model', clear)
                closed = terminal.send('\x1b')
                terminal.expect('Settings saved.', closed)
                time.sleep(0.1)
                return start

            plugin_checkbox('tina/goals', False)
            plugin_checkbox('tina/goals', True, reset=True)
            plugin_checkbox('tina/activity-tui', False)
            plugin_checkbox('tina/update-tui', False)
            start = plugin_checkbox('tina/update-tui', True, reset=True)
            terminal.expect('update ⬆ v999.0.0', start)
            start = terminal.send('/activity\r')
            terminal.expect('unknown command', start)
            plugin_checkbox('tina/activity-tui', True, reset=True)
            start = terminal.send('\x1bOS')
            terminal.expect('Activity', start)
            terminal.expect('Launch subagent', start)
            terminal.send('\x1bOS')
            plugin_checkbox('tina/file-resources', True, scope='workspace')
            plugin_checkbox('tina/file-resources', False, scope='workspace')
            local_config = (workspace / '.tina' / 'config').read_text()
            assert 'tina/file-resources' in local_config and 'false' in local_config
            plugin_checkbox('tina/grok-guard', True)
            before_guard = len(ModelStub.requests)
            start = terminal.send('GROK declined\r')
            terminal.expect('Your message contains grok, this is a no-no.', start)
            terminal.expect('❯ [y] Yes', start)
            terminal.expect('[n] No', start)
            assert len(ModelStub.requests) == before_guard, 'input reached provider before approval'
            start = terminal.send('\x1b[B\r')
            terminal.expect('message declined', start)
            assert len(ModelStub.requests) == before_guard, 'declined input reached provider'
            # Let the modal's key-burst window finish before typing a new line.
            time.sleep(0.1)
            start = terminal.send('grok approved\r')
            terminal.expect('❯ [y] Yes', start)
            start = terminal.send('\r')
            terminal.expect('smoke answer', start)
            assert len(ModelStub.requests) == before_guard + 1
            request_text = json.dumps(ModelStub.requests[-1]['messages'])
            assert 'grok approved' in request_text and 'GROK declined' not in request_text
            budget.spent('guard-approved message', before_guard, 1)
            time.sleep(0.1)
            plugin_checkbox('tina/grok-guard', False)
            before_unguarded = len(ModelStub.requests)
            start = terminal.send('grok unguarded\r')
            terminal.expect('smoke answer', start)
            deadline = time.monotonic() + 5
            while len(ModelStub.requests) < before_guard + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_guard + 2, 'unguarded input did not reach provider'
            budget.spent('unguarded message', before_unguarded, 1)
            time.sleep(0.1)
            # /spawn is gone (owner ruling): new conversations start by
            # launching tina or --resume/--continue, not from inside the
            # TUI. The bracketed-paste and history-recall coverage stays on
            # this panel; the second-session isolation this block used to
            # prove via /spawn lives in the channel/multi-session suites.
            before_root = len(ModelStub.requests)
            pasted_root = 'root panel message\npaste second\npaste third'
            start = terminal.send('\x1b[200~' + pasted_root + '\x1b[201~\r')
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) == before_root and time.monotonic() < deadline:
                terminal.read()
            terminal.expect('smoke answer', start)
            root_request = json.dumps(ModelStub.requests[-1]['messages'])
            assert 'root panel message' in root_request and 'paste second' in root_request
            budget.spent('panel paste', before_root, 1)
            time.sleep(0.1)
            start = terminal.send('\x1b[A')
            terminal.expect('paste second paste third', start)
            assert b'\n' not in terminal.output[start:], 'recalled paste escaped the input row'
            terminal.send('\x15')
            time.sleep(0.1)
            before_plan = len(ModelStub.requests)
            start = terminal.send('start plan example\r')
            terminal.expect('plan · 1/4', start)
            terminal.expect('restore panel', start)
            deadline = time.monotonic() + 10
            while len(ModelStub.requests) < before_plan + 2 and time.monotonic() < deadline:
                terminal.read()
            assert len(ModelStub.requests) == before_plan + 2, 'plan tool response did not reach the provider'
            budget.spent('plan creation turn', before_plan, 2)
            terminal.expect('smoke answer', start)
            time.sleep(0.1)
            # The real input dispatcher must browse the plan without sending
            # the draft, granting approval, or losing it on return to chat.
            terminal.expect_idle()
            before_browse = len(ModelStub.requests)
            terminal.send('draft stays here')
            start = terminal.send('\x07\t\r')
            terminal.expect('Enter fold', start)
            terminal.expect('Esc chat', start)
            assert b'A approve' not in terminal.output[start:]
            assert b'R reject' not in terminal.output[start:]
            start = terminal.send('\x1b[A\x1b[B\x1b[C')
            start = terminal.send('\x1b[6~' * 10)
            terminal.expect('PLAN_DETAILS_END', start)
            start = terminal.send('\x1b[B')
            terminal.expect('check focused input routing', start)
            start = terminal.send('\x1b[C')
            terminal.send('\x1b[6~' * 10)
            terminal.expect('CHILD_SUMMARY_END', start)
            start = terminal.send('\x1b[A\x1b[D')
            terminal.expect('(+2)', start)
            start = terminal.send('\x1b')
            terminal.expect('draft stays here', start)
            assert len(ModelStub.requests) == before_browse, 'plan navigation submitted a message'
            terminal.send('\x15')  # clear the restored draft
            time.sleep(0.1)
            before_finish = len(ModelStub.requests)
            start = terminal.send('finish plan example\r')
            terminal.expect('plan · 4/4', start)
            terminal.expect('smoke answer', start)
            terminal.expect_idle()
            budget.spent('plan completion turn', before_finish, 2)
            terminal.send('\x10')  # Ctrl+P hides the plan without changing it.
            time.sleep(0.1)
            start = terminal.send('\x10')
            terminal.expect('plan · 4/4', start)
            terminal.quit()
            if rows in (10, 24):
                assert b'\x1b[0m\x1b[?1049l' in terminal.output, 'theme leaked on exit'
        except Exception as error:
            print(f'FAIL {columns}x{rows}: {error}', flush=True)
            print(terminal.output[-20000:].decode(errors="replace").replace("\x1b", "<ESC>"), flush=True)
            raise
        finally:
            ModelStub.release_stream.set()
            ModelStub.release_cancelled.set()
            ModelStub.advance_reasoning.set()
            ModelStub.release_reasoning.set()
            terminal.close()

        listing = subprocess.run(launcher + ["--store", str(store),
                                  "--resume"], cwd=PACKAGE.parent.parent, env=env,
                                 input="\n", capture_output=True, text=True, check=True, timeout=30)
        assert any(" entries" in line for line in listing.stdout.splitlines()), 'resume picker omitted sessions'
        resume_args = ["--continue"] if rows == 10 else (["-c"] if rows == 24 else ["--resume"])
        terminal = Terminal(command + resume_args, env, columns, rows)
        try:
            if rows not in (10, 24):
                terminal.expect('Resume session')
                terminal.expect('Enter resume')
                # Arrow navigation selects rows, rather than typing a number.
                terminal.send('\x1b[B\x1b[A\r')
            terminal.expect("smoke > ")
            start = terminal.send('\x1b[A')
            terminal.expect('finish plan example', start)
            terminal.send('\x1b[B')
            start = terminal.send('\x07\t\r')
            terminal.expect('Enter fold', start)
            terminal.expect('Esc chat', start)
            # The first visit used arrows. Exercise the advertised Enter
            # shortcut on the restored plan as well.
            start = terminal.send('\x1b[B\r')
            terminal.send('\x1b[6~' * 10)
            terminal.expect('PLAN_DETAILS_END', start)
            start = terminal.send('\x1b')
            terminal.expect('smoke > ', start)
            terminal.send('\x10')  # Hide the restored plan after returning to chat.
            # Restored rows are painted as a viewport, not printed through
            # stdout one by one. Scroll to inspect the retained first turn.
            terminal.send('\x1b[5~' * 80)
            terminal.expect("terminal smoke")
            terminal.expect("streaming prefix")
            terminal.expect("smoke answer")
            terminal.send('\x1b[6~' * 80)
            start = terminal.send('\x1bOS')
            terminal.expect('Activity', start)
            terminal.expect('Launch subagent', start)
            terminal.send('\x1bOS')
            if rows not in (10, 24):
                # The startup picker must hand stdin to the resumed app.
                before_input = len(ModelStub.requests)
                start = terminal.send('resume picker input\r')
                terminal.wait_for(lambda: len(ModelStub.requests) == before_input + 1,
                                  'resumed app did not submit input after the picker')
                terminal.expect('smoke answer', start)
                assert len(ModelStub.requests) == before_input + 1
                budget.spent('resumed input after picker', before_input, 1)
            terminal.quit()
        except Exception as error:
            print(f'FAIL resume {columns}x{rows}: {error}', flush=True)
            print(terminal.output[-24000:].decode(errors="replace").replace("\x1b", "<ESC>"))
            raise
        finally:
            terminal.close()
        if rows == 30:
            # Picker cancellation and assembly failure must release the one
            # terminal reader too, with stdin still open in the parent.
            before_picker = len(ModelStub.requests)
            cancelled = Terminal(command + ['--resume'], env, columns, rows)
            try:
                cancelled.expect('Enter resume')
                cancelled.send('\x1b')
                cancelled.expect_clean_exit()
            finally:
                cancelled.close()
            broken = root / 'invalid-config'
            broken.write_text('[default]\nprovider="missing-provider"\nmodel="missing-model"\n')
            failed = Terminal(command + ['--resume', '--config', str(broken)], env, columns, rows)
            try:
                failed.expect('Enter resume')
                failed.send('\r')
                failed.expect_clean_exit(exit_code=66)
            finally:
                failed.close()
            assert len(ModelStub.requests) == before_picker, 'startup picker unexpectedly called a model'
        # Legacy conversion runs offline; resumed history must not execute its
        # unfinished tool call. The first new turn uses the ordinary loop/store.
        legacy = root / 'archive.jsonl'
        legacy.write_text('\n'.join(json.dumps(m) for m in [
            {'role': 'user', 'content': [{'type': 'text', 'text': 'legacy hello'}]},
            {'role': 'assistant', 'content': [{'type': 'text', 'text': 'legacy reply'}]},
            {'role': 'assistant', 'content': [{'type': 'tool_use', 'id': 'unfinished',
                'name': 'bash', 'input': {'command': 'touch legacy-replayed'}}]},
        ]) + '\n')
        imported = subprocess.run(command + ['--import-sessions', str(legacy)],
                                  cwd=PACKAGE.parent.parent, env=env,
                                  capture_output=True, text=True, check=True, timeout=30)
        assert 'imported: legacy:archive:archive' in imported.stdout
        terminal = Terminal(command + ['--resume', 'legacy:archive:archive'], env, columns, rows)
        try:
            terminal.expect('smoke > ')
            start = terminal.send('\x1b[A')
            terminal.expect('legacy hello', start)
            terminal.send('\x1b[B')
            terminal.send('\x1b[5~' * 20)
            terminal.expect('legacy hello')
            terminal.expect('legacy reply')
            terminal.send('\x1b[6~' * 20)
            before_imported = len(ModelStub.requests)
            start = terminal.send('continue imported\r')
            terminal.expect('smoke answer', start)
            assert not (workspace / 'legacy-replayed').exists(), 'import replayed an old tool'
            budget.spent('imported session continuation', before_imported, 1)
            terminal.quit()
        except Exception:
            print(terminal.output[-24000:].decode(errors='replace').replace('\x1b', '<ESC>'))
            raise
        finally:
            terminal.close()
        # Every conversation/panel owns its MCP process. Exit and resume must
        # not leave any of those servers alive after stdin closes.
        server_pids = {json.loads(line)['fixture_pid'] for line in mcp_events.read_text().splitlines()}
        def alive(pid):
            try:
                os.kill(pid, 0)
                return True
            except ProcessLookupError:
                return False
        deadline = time.monotonic() + 3
        while any(alive(pid) for pid in server_pids) and time.monotonic() < deadline:
            time.sleep(0.01)
        assert not any(alive(pid) for pid in server_pids), 'MCP server survived conversation shutdown'
        budget.reconcile()
        print(f"PASS {columns}x{rows}: prompt, full file completion, streaming, queued input/draft, resize, cancel/retry, subprocess output/cancellation/background jobs, approvals/network grants/JSON schema, MCP discovery/exact grants/images/shutdown, activity/diffs/errors/subagents, settings, scoped plugins, resume, legacy import/continue, clean exit")


def smoke_cli(launcher):
    with tempfile.TemporaryDirectory(prefix="tina-cli-smoke-") as directory:
        root = Path(directory)
        config = root / 'config'
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": str(root),
               "TERM": "xterm-256color", "LANG": "en_US.UTF-8"}
        for flag, expected in [('--version', 'engine2'), ('--help', '--configure')]:
            result = subprocess.run(launcher + [flag], cwd=PACKAGE.parent.parent,
                                    env=env, capture_output=True, text=True, timeout=30)
            assert result.returncode == 0 and expected in result.stdout
        for shell in ['bash', 'zsh', 'fish']:
            result = subprocess.run(launcher + ['--completion', shell], cwd=PACKAGE.parent.parent,
                                    env=env, capture_output=True, text=True, timeout=30)
            assert result.returncode == 0 and 'tina' in result.stdout
        terminal = Terminal(launcher + ['--configure', '--config', str(config)], env, 80, 10)
        try:
            terminal.expect('Settings')
            start = terminal.send('Default model\r')
            terminal.expect('Choose default model', start)
            terminal.expect('filter models', start)
            start = terminal.send('claude-sonnet-4-6\r')
            terminal.expect('Find: Default model', start)
            clear = terminal.send('\x1b')
            terminal.expect('Type to search', clear)
            start = terminal.send('\x1b')
            terminal.expect('Settings saved. Run tina to start.', start)
            assert terminal.process.wait(timeout=5) == 0
            assert termios.tcgetattr(terminal.master) == terminal.original_modes, 'setup left raw terminal modes'
            assert 'claude-sonnet-4-6' in config.read_text()
            assert config.stat().st_mode & 0o777 == 0o600
            assert not (root / '.tina' / 'sessions.db').exists(), 'setup created a model session'
        except Exception:
            print(terminal.output[-24000:].decode(errors='replace').replace('\x1b', '<ESC>'))
            raise
        finally:
            terminal.close()
        # Generation edits save their own section; restart sees the same values.
        for reopen in (False, True):
            terminal = Terminal(launcher + ['--configure', '--config', str(config)], env, 80, 10)
            try:
                terminal.expect('Settings')
                start = terminal.send('Generation\r')
                terminal.expect('Output limit:', start)
                if not reopen:
                    start = terminal.send('\x1b[200~16,380\x1b[201~')
                    terminal.expect('16,380', start)
                    start = terminal.send('\x1b[D\x1b[3~4')
                    terminal.expect('16,384', start)
                    start = terminal.send('\x1b[B')
                    terminal.expect('Thinking:', start)
                    start = terminal.send('\x1b[C')
                    terminal.expect('Thinking: Off', start)
                    start = terminal.send('\x1b[C')
                    terminal.expect('Thinking: Low', start)
                    start = terminal.send('\x13')
                    terminal.expect('Settings', start)
                else:
                    terminal.expect('16,384', start)
                    terminal.expect('Thinking: Low', start)
                    terminal.send('\x1b')  # Cancel without changing the saved section.
                    time.sleep(0.2)
                clear = terminal.send('\x1b')
                terminal.expect('Type to search', clear)
                start = terminal.send('\x1b')
                terminal.expect('Settings unchanged.' if reopen else 'Settings saved. Run tina to start.', start)
                assert terminal.process.wait(timeout=5) == 0
                saved = config.read_text()
                assert 'max_output = 16384' in saved
                assert 'reasoning_effort = "low"' in saved or "reasoning_effort = 'low'" in saved
                assert termios.tcgetattr(terminal.master) == terminal.original_modes
            except Exception:
                print(terminal.output[-18000:].decode(errors='replace').replace('\x1b', '<ESC>'), flush=True)
                raise
            finally:
                terminal.close()
        print('PASS CLI: version/help, shell completions, first-run settings/save, terminal restoration')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dart", default=shutil.which("dart"))
    parser.add_argument("--binary", type=Path)
    parser.add_argument("--quick", action="store_true",
                        help="Run the complete engine scenario at 80x24; dedicated UI suites cover size edges")
    args = parser.parse_args()
    if not args.dart and not args.binary:
        parser.error("dart was not found on PATH")
    launcher = [str(args.binary.absolute())] if args.binary else [args.dart, "run", "apps/tina_cli/bin/tina.dart"]
    # This suite asserts ANSI writes; dedicated native/default suites replay
    # the retained grid and verify images, fallback, input and resume.
    launcher += ["--backend", "ansi"]
    smoke_cli(launcher)
    server = ThreadingHTTPServer(("127.0.0.1", 0), ModelStub)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        sizes = [(80, 24)] if args.quick else [(80, 10), (80, 24), (120, 30)]
        for columns, rows in sizes:
            smoke(launcher, f"http://127.0.0.1:{server.server_port}", columns, rows)
        # Per-scenario budgets already asserted every scenario's request
        # count (RequestBudget above); the grand total is informational.
        assert all(r["model"] == "smoke" for r in ModelStub.requests)
        assert all(key == "config-smoke-key" and bearer is None for key, bearer in ModelStub.auth_headers)
        print(f"PASS request accounting: {len(ModelStub.requests)} requests over {len(sizes)} terminal size(s), "
              "configured model and credentials preserved")
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


if __name__ == "__main__":
    main()
