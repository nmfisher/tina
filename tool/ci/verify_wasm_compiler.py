#!/usr/bin/env python3
"""Verify the released compiler add-on on a clean machine: no toolchain, no PATH.

Drives the released `tina-wasm-host --headless` over its pipes protocol with a
loopback model stub (the harness is the human: approvals come as events and
are answered), in the layout install.sh --wasm --with-compiler produces:

  <install>/bin/system-instruction.component.wasm
  <install>/bin/tina-wasm-host
  <install>/lib/libtina_dart_compiler.{so,dylib}   (installed in phase 2)

  1. Boot WITHOUT the add-on: plugin_build must report the honest
     no-toolchain answer — the download ask (denied here) → a clean failure
     naming `tina compiler install`. Nothing else may happen.
  2. Install the add-on from the release asset (gzip -dc into lib/, mode
     755), tying it to what the host baked: the .gz's sha256 and size and
     the decompressed library's sha256 must equal the .bake.env record.
  3. With the add-on: plugin_build (the artifact consent is allowed) →
     plugin_status → plugin_load → plugin_status shows the greet artifact →
     greet__echo → plugin_unload. The host's stderr must show the add-on was
     found by discovery and verified against the baked digest.
  4. Fail closed: a tampered library on disk is never executed. The host
     sees it as stale and tries to replace it from the baked URL; before
     the release is published that download fails and the tampered bytes
     stay untouched (nothing ran); on a re-run of a published release it is
     replaced by the verified download and the build succeeds. Both are
     asserted to be one of exactly those two outcomes.

PATH is scrubbed to the system directories and HOME is a scratch dir; the
script asserts no Dart or Rust toolchain is reachable. Exit 0 after the
last PASS line, 1 on the first failed assertion (with the host's stderr).
"""

import argparse
import gzip
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
from queue import Empty, Queue
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time

STATE = {'artifact': None}


def call_id(prompt):
    return 'fixture-' + re.sub(r'\W+', '-', prompt.lower())


# The scripted model: one tool call per prompt, text otherwise.
CALLS = {
    'build the greet plugin': ('plugin_build', 'source_dir'),
    'plugin status': ('plugin_status', None),
    'unload the build mount': ('plugin_unload', None),
    'load the greet plugin': ('plugin_load', None),
    'call greet': ('greet__echo', None),
    'unload greet': ('plugin_unload', None),
}


class ModelStub(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        request = json.loads(self.rfile.read(int(self.headers['Content-Length'])))
        content = request['messages'][-1]['content']
        prompt = content if isinstance(content, str) else ''.join(
            block['text'] for block in content if block['type'] == 'text')
        name, source_key = CALLS.get(prompt.strip().lower(), (None, None))
        if name == 'plugin_build':
            arguments = {'source_dir': STATE['source_dir']}
        elif name == 'plugin_load':
            arguments = {'id': 'greet', 'artifact': STATE['artifact'] or ''}
        elif name == 'greet__echo':
            arguments = {'text': 'through the add-on'}
        elif name == 'plugin_status':
            arguments = {}
        elif name == 'plugin_unload':
            arguments = {'id': 'greet-plugin' if prompt.strip().lower().startswith('unload the') else 'greet'}
        else:
            block = {'type': 'text', 'text': ''}
            delta = {'type': 'text_delta', 'text': 'Fixture response'}
            stop_reason = 'end_turn'
            name = None
        if name is not None:
            block = {'type': 'tool_use', 'id': call_id(prompt), 'name': name, 'input': {}}
            delta = {'type': 'input_json_delta', 'partial_json': json.dumps(arguments)}
            stop_reason = 'tool_use'
        events = [
            {'type': 'message_start', 'message': {'id': 'fixture', 'role': 'assistant',
             'content': [], 'usage': {'input_tokens': 1, 'output_tokens': 0}}},
            {'type': 'content_block_start', 'index': 0, 'content_block': block},
            {'type': 'content_block_delta', 'index': 0, 'delta': delta},
            {'type': 'content_block_stop', 'index': 0},
            {'type': 'message_delta', 'delta': {'stop_reason': stop_reason},
             'usage': {'output_tokens': 2}},
            {'type': 'message_stop'},
        ]
        self.send_response(200)
        self.send_header('Content-Type', 'text/event-stream')
        self.end_headers()
        for event in events:
            self.wfile.write(f"event: {event['type']}\ndata: {json.dumps(event)}\n\n".encode())


def sha256(path):
    digest = hashlib.sha256()
    with open(path, 'rb') as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b''):
            digest.update(chunk)
    return digest.hexdigest()


def parse_env(path):
    values = {}
    for line in Path(path).read_text(encoding='utf-8').splitlines():
        if line and not line.startswith('#') and '=' in line:
            key, value = line.split('=', 1)
            values[key.strip()] = value.strip()
    return values


class Host:
    """One `tina-wasm-host --headless` session: requests in, events out."""

    def __init__(self, binary, workspace, config, store, env, stderr_path):
        self.stderr = open(stderr_path, 'w+', encoding='utf-8')
        self.process = subprocess.Popen(
            [str(binary), '--headless', f'--config-file={config}', f'--store-file={store}'],
            cwd=workspace, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=self.stderr, text=True, encoding='utf-8')
        self.lines = Queue()
        threading.Thread(target=self._read, daemon=True).start()

    def _read(self):
        for line in self.process.stdout:
            self.lines.put(line)
        self.lines.put(None)

    def send(self, **request):
        self.process.stdin.write(json.dumps(request) + '\n')
        self.process.stdin.flush()

    def expect(self, predicate, what, timeout=120):
        deadline = time.monotonic() + timeout
        while True:
            try:
                line = self.lines.get(timeout=max(0, deadline - time.monotonic()))
            except Empty as error:
                raise AssertionError(f'{what}: runner stopped emitting events') from error
            assert line is not None, f'{what}: runner exited early'
            event = json.loads(line)
            assert event['type'] != 'error', f'{what}: error event {event}'
            if predicate(event):
                return event

    def ready(self):
        return self.expect(lambda e: e['type'] == 'ready', 'ready frame')

    def turn(self, id, prompt, approve=None, deny=None):
        """Submit one line; return (tool_result_content, approvals_seen).

        approve / deny: predicates on the approval event's operation.
        """
        self.send(op='submit', id=id, line=prompt)
        result = None
        approvals = []
        while True:
            event = self.expect(
                lambda e: e['type'] == 'approval'
                or (e['type'] == 'receipt' and e['id'] == id
                    and e['state'] in ('completed', 'failed', 'cancelled'))
                or (e['type'] == 'entry' and any(
                    block.get('tool_use_id') == call_id(prompt)
                    for block in content_blocks(e))),
                f'{id}: waiting for approval / receipt / tool result')
            if event['type'] == 'approval':
                approvals.append(event)
                operation = event.get('operation', '')
                if deny and deny(operation):
                    self.send(op='approve', id=event['id'], decision='deny')
                elif approve and approve(operation):
                    self.send(op='approve', id=event['id'], decision='allow')
                else:
                    raise AssertionError(f'{id}: unexpected approval {event}')
            elif event['type'] == 'entry':
                for block in content_blocks(event):
                    if block.get('tool_use_id') == call_id(prompt):
                        result = block
            else:
                assert event['state'] == 'completed', f'{id}: receipt {event}'
                return result, approvals

    def shutdown(self):
        try:
            self.send(op='shutdown')
            code = self.process.wait(timeout=30)
            assert code == 0, f'shutdown exit {code}'
        finally:
            if self.process.poll() is None:
                self.process.kill()
                self.process.wait(timeout=5)
            self.stderr.flush()

    def stderr_text(self):
        self.stderr.flush()
        self.stderr.seek(0)
        return self.stderr.read()


def content_blocks(event):
    content = event.get('entry', {}).get('message', {}).get('content')
    return content if isinstance(content, list) else []


def tool_text(block):
    content = block.get('content')
    if isinstance(content, list):
        return ''.join(part.get('text', '') for part in content if isinstance(part, dict))
    return str(content)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--host', type=Path, required=True, help='the released tina-wasm-host')
    parser.add_argument('--tag', required=True, help='the release tag')
    parser.add_argument('--target', required=True, help='linux-x64 | macos-arm64')
    parser.add_argument('--fixture', type=Path, required=True, help='the greet plugin source')
    parser.add_argument('--allow-download', action='store_true',
                        help='phase 1 answers the download ask with allow instead of deny: the '
                             'first-run experience (absent → ask → download from the baked URL → '
                             'install → compile). Needs the baked URL to be reachable.')
    args = parser.parse_args()

    assets = sorted(Path('.').glob(f'libtina_dart_compiler-{args.tag}-{args.target}.*.gz'))
    bake_files = sorted(Path('.').glob(f'libtina_dart_compiler-{args.tag}-{args.target}.*.bake.env'))
    assert len(assets) == 1 and len(bake_files) == 1, (
        f'expected one add-on asset and one .bake.env for {args.tag}/{args.target}, '
        f'found {[a.name for a in assets]} / {[b.name for b in bake_files]}')
    asset, bake_file = assets[0], bake_files[0]
    bake = parse_env(bake_file)
    for key in ('TINA_DART_COMPILER_TAG', 'TINA_DART_COMPILER_URL', 'TINA_DART_COMPILER_SHA256',
                'TINA_DART_COMPILER_SIZE', 'TINA_DART_COMPILER_LIB_SHA256'):
        assert bake.get(key), f'{bake_file}: missing {key}'
    ext = 'dylib' if asset.name.endswith('.dylib.gz') else 'so'
    assert ext == ('dylib' if sys.platform == 'darwin' else 'so'), (
        f'the asset {asset.name} is not this platform\'s')

    # A clean machine: the system dirs on PATH and nothing of ours; a scratch HOME.
    # TMPDIR too: the host's default plugin-build work root lives under it
    # (<TMPDIR>/tina-plugin-builds), so the compiled artifact is findable
    # and leaves with the scratch dir.
    env = {'PATH': os.defpath, 'HOME': None, 'TMPDIR': None, 'TERM': 'xterm-256color',
           'LANG': 'en_US.UTF-8'}
    for tool in ('dart', 'dartaotruntime', 'cargo', 'rustc', 'tina'):
        found = shutil.which(tool, path=os.defpath)
        assert found is None, f'{tool} is reachable on the scrubbed PATH ({found}): not a clean machine'

    with tempfile.TemporaryDirectory(prefix='tina-wasm-compiler-') as directory, \
            ThreadingHTTPServer(('127.0.0.1', 0), ModelStub) as server:
        root = Path(directory).resolve()
        home = root / 'home'
        home.mkdir()
        env['HOME'] = str(home)
        tmp = root / 'tmp'
        tmp.mkdir()
        env['TMPDIR'] = str(tmp)
        workspace = root / 'workspace'
        workspace.mkdir()
        (workspace / '.tina').mkdir()
        store = workspace / '.tina' / 'sessions.jsonl'
        store.touch()
        source = workspace / 'greet-plugin'
        shutil.copytree(args.fixture, source)
        STATE['source_dir'] = str(source)
        config = workspace / 'fixture.toml'
        config.write_text(
            'version = 1\n[default]\nprovider = "local"\nmodel = "smoke"\n'
            '[providers.local]\nwire = "anthropic"\napi_key = "fixture-key"\n'
            f'base_url = "http://127.0.0.1:{server.server_port}/v1"\n'
            'models = ["smoke|Smoke model"]\n', encoding='utf-8')
        # install.sh --wasm --with-compiler's layout: bin/ beside lib/.
        install = root / 'install'
        (install / 'bin').mkdir(parents=True)
        shutil.copy2(args.host.resolve(), install / 'bin' / 'tina-wasm-host')
        for component in ('system-instruction.component.wasm', 'grok-guard.component.wasm'):
            shutil.copy2(args.host.resolve().with_name(component), install / 'bin')
        (install / 'bin' / 'tina-wasm-host').chmod(0o755)
        lib_dir = install / 'lib'
        lib_dir.mkdir()
        library = lib_dir / f'libtina_dart_compiler.{ext}'
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            # ── 1. without the add-on: the honest no-toolchain report ──────────
            host = Host(install / 'bin' / 'tina-wasm-host', workspace, config, store, env,
                        root / 'phase1.stderr')
            try:
                host.ready()
                if args.allow_download:
                    # First run: the ask, allowed → download from the baked URL,
                    # verified against the baked digests, installed, compiled.
                    result, approvals = host.turn(
                        'build0', 'Build the greet plugin',
                        approve=lambda op: op in ('download the Dart compiler add-on',
                                                  'install local plugin build'))
                    operations = [a['operation'] for a in approvals]
                    assert operations[:1] == ['download the Dart compiler add-on'], operations
                    assert 'install local plugin build' in operations, operations
                    text = tool_text(result)
                    assert not result.get('is_error'), text
                    assert 'built ' in text and 'origin local' in text, text
                    stderr = host.stderr_text()
                    assert 'installed at' in stderr, 'the host must log the consented install:\n' + stderr[-3000:]
                    print('PASS first run: plugin_build asked, the host downloaded and verified '
                          'the add-on from the baked URL, and compiled', flush=True)
                else:
                    result, approvals = host.turn(
                        'build0', 'Build the greet plugin',
                        deny=lambda op: op == 'download the Dart compiler add-on')
                    assert approvals and approvals[0]['operation'] == 'download the Dart compiler add-on', (
                        f'without the add-on the build must ask to download it first: {approvals}')
                    assert 'Dart compiler add-on' in approvals[0]['reason'], approvals[0]
                    text = tool_text(result)
                    assert result.get('is_error'), text
                    assert 'declined' in text and 'tina compiler install' in text, text
                    print('PASS no toolchain: plugin_build asks for the add-on and reports cleanly', flush=True)
                    status, _ = host.turn('status0', 'Plugin status')
                    assert 'registry:' in tool_text(status), tool_text(status)
            finally:
                host.shutdown()
            if args.allow_download:
                assert library.is_file(), 'the consented install must have landed in <install>/lib/'
            else:
                assert not library.exists(), 'phase 1 must not have installed anything'

            # ── 2. the add-on in lib/, tied to the bake ──
            assert sha256(asset) == bake['TINA_DART_COMPILER_SHA256'], (
                f'{asset}: sha256 != the baked TINA_DART_COMPILER_SHA256')
            assert asset.stat().st_size == int(bake['TINA_DART_COMPILER_SIZE']), (
                f'{asset}: size != the baked TINA_DART_COMPILER_SIZE')
            if not args.allow_download:
                # install.sh --with-compiler's step: gzip -dc into lib/, 755.
                with gzip.open(asset, 'rb') as handle, open(library, 'wb') as out:
                    shutil.copyfileobj(handle, out)
                library.chmod(0o755)
            assert sha256(library) == bake['TINA_DART_COMPILER_LIB_SHA256'], (
                f'{library}: sha256 != the baked TINA_DART_COMPILER_LIB_SHA256')
            print(f'PASS add-on installed: {library.name} matches the baked digests', flush=True)

            # ── 3. with the add-on: build → status → load → status → echo → unload ─
            host = Host(install / 'bin' / 'tina-wasm-host', workspace, config, store, env,
                        root / 'phase2.stderr')
            try:
                host.ready()
                result, approvals = host.turn(
                    'build1', 'Build the greet plugin',
                    approve=lambda op: op == 'install local plugin build')
                text = tool_text(result)
                assert not result.get('is_error'), text
                if not args.allow_download:
                    # (In the consented mode phase 1 already remembered the
                    # artifact hash: consent is asked once per hash.)
                    assert approvals and approvals[0]['operation'] == 'install local plugin build', approvals
                assert 'built ' in text and 'origin local' in text, text
                # The registry composition mounts the fresh build itself, under
                # the id derived from the source dir (greet-plugin); the artifact
                # is the host's build output (deterministic per source dir).
                artifact = tmp / 'tina-plugin-builds' / 'build' / 'out' / 'greet-plugin.component.wasm'
                assert artifact.is_file() and artifact.stat().st_size > 0, f'no artifact at {artifact}'
                STATE['artifact'] = str(artifact)
                print('PASS plugin_build: the add-on compiled the greet plugin (artifact consent asked)', flush=True)
                status, _ = host.turn('status1', 'Plugin status')
                assert 'registry[greet-plugin]: plugin example/greet' in tool_text(status), tool_text(status)
                print('PASS plugin_status: the build is mounted in the host registry', flush=True)
                # Drop the build's mount so plugin_load below is the one mount
                # the echo and the final unload exercise.
                unmounted, _ = host.turn('unmount0', 'Unload the build mount')
                assert tool_text(unmounted).startswith('unloaded greet-plugin'), tool_text(unmounted)
                loaded, _ = host.turn('load1', 'Load the greet plugin')
                text = tool_text(loaded)
                assert 'loaded greet' in text and 'example/greet' in text, text
                print('PASS plugin_load: the greet artifact is mounted', flush=True)
                status, _ = host.turn('status2', 'Plugin status')
                assert 'registry[greet]: plugin example/greet' in tool_text(status), tool_text(status)
                print('PASS plugin_status: the greet artifact is live in the host registry', flush=True)
                echoed, _ = host.turn('echo1', 'Call greet')
                text = tool_text(echoed)
                assert text.strip() == 'echo: through the add-on', text
                print('PASS greet__echo: the plugin compiled by the add-on answers', flush=True)
                unloaded, _ = host.turn('unload1', 'Unload greet')
                assert tool_text(unloaded).startswith('unloaded greet'), tool_text(unloaded)
                print('PASS plugin_unload', flush=True)
            finally:
                host.shutdown()
            stderr = host.stderr_text()
            assert 'verified' in stderr and 'compiler add-on' in stderr, (
                'the host must report the add-on found and verified by discovery:\n' + stderr[-3000:])
            assert 'stale' not in stderr, stderr[-3000:]

            # ── 4. fail closed: a tampered library is never executed ───────────
            library.write_bytes(b'not the add-on: tampered after install\n' * 1024)
            tampered_sha = sha256(library)
            host = Host(install / 'bin' / 'tina-wasm-host', workspace, config, store, env,
                        root / 'phase3.stderr')
            try:
                host.ready()
                result, approvals = host.turn('build2', 'Build the greet plugin',
                                              approve=lambda op: op == 'install local plugin build')
            finally:
                host.shutdown()
            stderr = host.stderr_text()
            assert 'stale' in stderr and 'replacing' in stderr, (
                'the host must see the tampered library as stale and replace it, never load it:\n'
                + stderr[-3000:])
            text = tool_text(result)
            if sha256(library) == tampered_sha:
                # Before the release is published the baked URL has nothing:
                # the replacement fails closed and the build reports it.
                assert result.get('is_error') and 'add-on' in text, text
                print('PASS fail closed: the tampered library was not run; the replacement '
                      'download failed (release not published yet) and the build said so', flush=True)
            else:
                # A re-run of a published release: replaced by the verified download.
                assert sha256(library) == bake['TINA_DART_COMPILER_LIB_SHA256']
                assert 'built ' in text and 'origin local' in text, text
                print('PASS fail closed: the tampered library was replaced by the verified '
                      'download (published release) before anything ran', flush=True)
        except Exception:
            for name in ('phase1.stderr', 'phase2.stderr', 'phase3.stderr'):
                path = root / name
                if path.exists():
                    tail = path.read_text(encoding='utf-8', errors='replace')[-4000:]
                    if tail:
                        print(f'--- host stderr ({name}) ---\n{tail}', file=sys.stderr)
            raise
        finally:
            server.shutdown()
            worker.join()
    print('PASS clean-machine compiler add-on flow', flush=True)


if __name__ == '__main__':
    main()
