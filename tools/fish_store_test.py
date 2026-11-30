"""Offline N01 integration fixture. Only a loopback server may serve model bytes."""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, sys.argv[2] if sys.argv[1:2] == ['client'] else str(ROOT / 'assets'))
import mlx_tts_worker as worker

MODEL = 'fish_drama3_4bit'
FILES = {'config.json': b'{}', 'one.safetensors': b'a' * 8192, 'two.safetensors': b'b' * 16384}


def manifest(model):
    descriptor = worker.DRAMA_MODELS[model]
    return dict(repo=descriptor['repo'], revision=descriptor['revision'], files={
        name: dict(size=len(data), algorithm='sha256', digest=hashlib.sha256(data).hexdigest())
        for name, data in FILES.items()})


def client():
    from huggingface_hub import constants
    constants.DOWNLOAD_CHUNK_SIZE = 1024
    assert constants.ENDPOINT.startswith('http://127.0.0.1:')
    store, model, sources, ticket = sys.argv[3:]
    # Prevent accidental connections to a proxy or a real Hub endpoint.
    connect = socket.socket.connect
    def loopback(sock, address):
        if address[0] != '127.0.0.1':
            raise AssertionError('Non-fixture network destination')
        return connect(sock, address)
    with patch.object(worker, '_model_manifest', side_effect=manifest), patch.object(socket.socket, 'connect', loopback):
        try:
            pin = worker._fish_store(model, store, [], json.loads(sources), ticket or None,
                                     Path(sys.argv[2]) / 'private-receipts')
            print(json.dumps(dict(pin=str(pin))))
        except worker.FishDownloadRequired as error:
            print(json.dumps(error.choice))


class StoreTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.store = self.root / 'shared'
        self.requests = []
        self.pause = False
        self.gate = threading.Event()
        test = self
        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                name = self.path.split('/')[-1]
                data = FILES[name]
                offset = int(self.headers.get('Range', 'bytes=0-')[6:-1])
                self.send_response(206 if offset else 200)
                self.send_header('Content-Length', str(len(data) - offset))
                if offset:
                    self.send_header('Content-Range', f'bytes {offset}-{len(data)-1}/{len(data)}')
                self.end_headers()
                sent = data[offset:]
                if test.pause:
                    sent = sent[:4096]
                test.requests.append((name, offset, len(sent)))
                self.wfile.write(sent)
                self.wfile.flush()
                if test.pause:
                    test.gate.wait(8)
        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        self.addCleanup(server.server_close)
        self.addCleanup(thread.join, 5)
        self.addCleanup(server.shutdown)
        self.addCleanup(self.gate.set)
        self.env = dict(os.environ, HF_ENDPOINT=f'http://127.0.0.1:{server.server_port}',
                        HF_HUB_OFFLINE='0', NO_PROXY='127.0.0.1', no_proxy='127.0.0.1')

    def start(self, ticket='', model=MODEL, sources=(), version='installed'):
        # Every operation uses a fresh process. Move the helper between launches
        # for the upgrade case, retaining only the store and immutable catalog.
        import shutil
        helper = self.root / version
        helper.mkdir(exist_ok=True)
        for name in ['mlx_tts_worker.py', 'fish_drama_models.json']:
            if not (helper / name).exists():
                shutil.copyfile(ROOT / 'assets' / name, helper / name)
        proc = subprocess.Popen([sys.executable, '-B', __file__, 'client', str(helper), str(self.store),
                                 model, json.dumps([str(source) for source in sources]), ticket], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, env=self.env)
        def cleanup():
            if proc.poll() is None:
                proc.kill()
            proc.communicate(timeout=5)
        self.addCleanup(cleanup)
        return proc

    def result(self, proc):
        out, err = proc.communicate(timeout=15)
        self.assertEqual(proc.returncode, 0, err)
        return json.loads(out)

    def run_client(self, **kwargs):
        return self.result(self.start(**kwargs))

    def test_cold_race_reuse_upgrade_switch_repair_and_cancel(self):
        choice = self.run_client()
        self.assertEqual(choice['remainingBytes'], sum(map(len, FILES.values())))
        self.assertEqual(self.requests, [])
        a, b = [self.start(ticket=choice['ticket']) for _ in range(2)]
        pin = Path(self.result(a)['pin'])
        self.assertEqual(self.result(b)['pin'], str(pin))
        self.assertCountEqual(self.requests, [(n, 0, len(d)) for n, d in FILES.items()])
        self.requests.clear()
        for version in ('installed', 'upgraded'):
            self.assertEqual(self.run_client(version=version)['pin'], str(pin))
        other = self.root / 'other-precision'
        other.mkdir()
        for name, data in FILES.items():
            (other / name).write_bytes(data)
        self.assertNotEqual(self.run_client(model='fish_drama3_8bit', sources=[other])['pin'], str(pin))
        self.assertEqual(self.run_client()['pin'], str(pin))
        self.assertEqual(self.requests, [])

        name = 'two.safetensors'
        blob = (pin / name).resolve()
        blob.write_bytes(b'x' * len(FILES[name]))
        choice = self.run_client()
        self.assertEqual(choice['remainingBytes'], len(FILES[name]))
        self.run_client(ticket=choice['ticket'])
        self.assertEqual(self.requests, [(name, 0, 16384)])
        blob.unlink()
        self.requests.clear()
        choice = self.run_client()
        self.pause = True
        process = self.start(ticket=choice['ticket'])
        partial = blob.parent.parent / '.staging' / pin.name / (blob.name + '.partial')
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and (not partial.exists() or partial.stat().st_size != 4096):
            time.sleep(.02)
        self.assertTrue(partial.exists())
        self.assertEqual(partial.stat().st_size, 4096)
        process.kill()
        process.communicate(timeout=5)
        self.pause = False
        self.gate.set()
        retry = self.run_client(ticket=choice['ticket'])
        self.assertEqual(retry['remainingBytes'], 12288)
        self.run_client(ticket=retry['ticket'])
        self.assertEqual(self.requests, [(name, 0, 4096), (name, 4096, 12288)])
        self.assertEqual(blob.read_bytes(), FILES[name])

    def test_import_combines_sources_without_aliasing_or_copying_private_files(self):
        source = self.root / 'legacy'
        source.mkdir()
        for name, data in FILES.items():
            (source / name).write_bytes(data)
        (source / 'private.txt').write_text('reader data')
        # Only matching files enter the store. A partial can be supplemented
        # later without granting write access to the legacy source.
        (source / 'one.safetensors').write_bytes(b'x' * 8192)
        choice = self.run_client(sources=[source])
        self.assertEqual(choice['remainingBytes'], 8192)
        second = self.root / 'other-legacy'
        second.mkdir()
        (second / 'one.safetensors').write_bytes(FILES['one.safetensors'])
        (source / 'one.safetensors').unlink()
        (source / 'one.safetensors').symlink_to(second / 'one.safetensors')
        self.assertEqual(self.run_client(sources=[source])['remainingBytes'], 8192)
        pin = Path(self.run_client(sources=[source, second])['pin'])
        self.assertEqual(self.requests, [])
        self.assertFalse((pin / 'private.txt').exists())
        for name in FILES:
            self.assertNotEqual((source / name).stat().st_ino, (pin / name).stat().st_ino)
        (source / 'one.safetensors').unlink()
        self.assertEqual(self.run_client()['pin'], str(pin))


if __name__ == '__main__':
    if sys.argv[1:2] == ['client']:
        client()
    else:
        unittest.main()
