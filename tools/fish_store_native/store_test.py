"""Cross-language pin-lock, URLSession transfer and verification fixtures.

Run with the N01 runtime Python (huggingface_hub installed) on macOS.
Both transfer implementations are restricted to this loopback server.
"""
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'assets'))
import mlx_tts_worker

MODEL = 'fish_drama3_4bit'
MODEL_DATA = mlx_tts_worker.DRAMA_MODELS[MODEL]
FILES = {
    'config.json': b'{"test": true}',
    'model-00001.safetensors': b'a' * 262144,
    'model-00002.safetensors': b'b' * 524288,
}
MANIFEST = {
    'repo': MODEL_DATA['repo'],
    'revision': MODEL_DATA['revision'],
    'source': 'fixture — no external transfer',
    'files': {
        name: {
            'size': len(data),
            'algorithm': 'git-sha1' if name == 'config.json' else 'sha256',
            'digest': hashlib.sha1(f'blob {len(data)}\0'.encode() + data).hexdigest()
            if name == 'config.json' else hashlib.sha256(data).hexdigest(),
        }
        for name, data in FILES.items()
    },
}


def python_client(config):
    from huggingface_hub import constants
    constants.DOWNLOAD_CHUNK_SIZE = 4096
    connect = socket.socket.connect
    constants.HF_HUB_OFFLINE = config['offline']
    assert constants.ENDPOINT == f"http://127.0.0.1:{config['port']}"

    def loopback(sock, address):
        if address != ('127.0.0.1', config['port']):
            raise AssertionError(f'Unexpected model transfer destination: {address!r}')
        return connect(sock, address)

    def progress(message, *, stage, **fields):
        print(json.dumps(dict(stage=stage, message=message, **fields)), file=sys.stderr)

    with (
        patch.object(mlx_tts_worker, '_model_manifest', return_value=MANIFEST),
        patch.object(mlx_tts_worker, '_progress', side_effect=progress),
        patch.object(socket.socket, 'connect', loopback),
    ):
        try:
            pin = mlx_tts_worker._fish_store(
                MODEL, config['store'], config['legacyCaches'], config['snapshots'],
                config['approval'], Path(config['receipts']))
            print(json.dumps({'pin': str(pin)}))
        except mlx_tts_worker.FishDownloadRequired as error:
            print(json.dumps(error.choice))


class NativeStoreTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        directory = tempfile.TemporaryDirectory()
        cls.addClassCleanup(directory.cleanup)
        cls.executable = Path(directory.name) / 'fish-store-probe'
        files = sorted((ROOT / 'macos' / 'FishStore').glob('*.swift'))
        files = [path for path in files if path.name != 'FishStoreBridge.swift']
        subprocess.run(
            ['swiftc', '-O', '-o', cls.executable, *files, Path(__file__).with_name('Probe.swift')],
            check=True, timeout=120,
        )

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name).resolve()
        self.store = self.root / 'shared 🐟'
        self.receipts = self.root / 'private-receipts'
        self.requests = []
        self.pause_name = None
        self.bad_range = False
        self.gate = threading.Event()
        self.first_request = threading.Event()
        self.sequence = 0
        self.models = self.root / 'models.json'
        self.checksums = self.root / 'checksums.json'
        self.models.write_text(json.dumps({MODEL: {
            'repo': MANIFEST['repo'], 'revision': MANIFEST['revision'], 'requiredFiles': list(FILES),
        }}))
        self.checksums.write_text(json.dumps({'schemaVersion': 2, 'variants': {MODEL: MANIFEST}}))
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
                    start = offset - 1 if test.bad_range else offset
                    self.send_header('Content-Range', f'bytes {start}-{len(data) - 1}/{len(data)}')
                self.end_headers()
                sent = data[offset:]
                pause = name == test.pause_name and not offset
                if pause:
                    sent = sent[:65536]
                test.requests.append((name, offset, len(sent)))
                test.first_request.set()
                try:
                    self.wfile.write(sent)
                    self.wfile.flush()
                    if pause:
                        test.gate.wait(5)
                        self.wfile.write(data[len(sent):])
                        self.wfile.flush()
                        test.requests.append((name, len(sent), len(data) - len(sent)))
                except (BrokenPipeError, ConnectionResetError):
                    pass

        self.server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        thread = threading.Thread(target=self.server.serve_forever)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(thread.join)
        self.addCleanup(self.server.shutdown)
        self.addCleanup(self.gate.set)

    def start(self, client='swift', **options):
        self.sequence += 1
        config = dict(
            action='resolve', modelID=MODEL, models=str(self.models), checksums=str(self.checksums),
            store=str(self.store), receipts=str(self.receipts), snapshots=[], legacyCaches=[],
            approval=None, offline=False, port=self.server.server_port,
        )
        config.update(options)
        config_file = self.root / f'config-{self.sequence}.json'
        config_file.write_text(json.dumps(config))
        endpoint = f'http://127.0.0.1:{self.server.server_port}'
        env = dict(os.environ, HF_ENDPOINT=endpoint, HF_HUB_OFFLINE='0',
                   NO_PROXY='127.0.0.1', no_proxy='127.0.0.1', PYTHONDONTWRITEBYTECODE='1')
        argv = [self.executable, config_file] if client == 'swift' else [
            sys.executable, '-B', __file__, '--python-client', config_file,
        ]
        proc = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=env)

        def cleanup():
            if proc.poll() is None:
                proc.kill()
            proc.communicate(timeout=5)

        self.addCleanup(cleanup)
        return proc

    def outcome(self, proc):
        out, err = proc.communicate(timeout=20)
        self.assertEqual(proc.returncode, 0, err)
        return json.loads(out), [json.loads(line) for line in err.splitlines() if line.startswith('{')]

    def result(self, client='swift', **options):
        return self.outcome(self.start(client, **options))[0]

    def test_one_acquisition_in_both_process_orderings_and_shared_receipts(self):
        for owner, peer in (('swift', 'python'), ('python', 'swift')):
            with self.subTest(owner=owner):
                self.store = self.root / f'shared {owner} 🐟'
                self.receipts = self.root / f'receipts {owner}'
                self.requests.clear()
                self.first_request.clear()
                choice = self.result(owner)
                self.assertEqual(choice, self.result(peer))
                self.assertEqual(choice['remainingBytes'], sum(map(len, FILES.values())))
                self.assertEqual(self.requests, [])
                self.pause_name = 'model-00001.safetensors'
                self.gate.clear()
                a = self.start(owner, approval=choice['ticket'])
                self.assertTrue(self.first_request.wait(5))
                b = self.start(peer, approval=choice['ticket'])
                time.sleep(0.25)
                self.assertIsNone(b.poll(), 'peer must wait on the same pin lock')
                self.gate.set()
                first, _ = self.outcome(a)
                self.assertIn('pin', first, first)

                second, peer_progress = self.outcome(b)
                self.assertIn('pin', second, second)

                self.assertEqual(second['pin'], first['pin'])
                self.assertFalse(any(message['message'].startswith(('Verifying ', 'Verifying pinned'))
                                     for message in peer_progress), peer_progress)
                self.assertEqual(len(list(self.receipts.glob('*.json'))), 1)
                for name, data in FILES.items():
                    self.assertEqual((Path(first['pin']) / name).read_bytes(), data)
                totals = {}
                for name, _, size in self.requests:
                    totals[name] = totals.get(name, 0) + size
                self.assertEqual(totals, {name: len(data) for name, data in FILES.items()})
                self.assertEqual(sum(offset == 0 for _, offset, _ in self.requests), len(FILES))
                self.requests.clear()
                self.assertEqual(self.result(peer, offline=True)['pin'], first['pin'])
                # An independently installed native executable reuses the same
                # immutable store and stat-bound receipt offline.
                upgraded = self.root / f'upgraded-{owner}'
                shutil.copy2(self.executable, upgraded)
                former = self.executable
                self.executable = upgraded
                try:
                    self.assertEqual(self.result(offline=True, action='open')['pin'], first['pin'])
                finally:
                    self.executable = former
                self.assertEqual(self.requests, [])

    def test_corrupt_shard_and_low_space_have_selective_real_progress(self):
        pins = self.result(approval=self.result()['ticket'])
        pin = Path(pins['pin'])
        name = 'model-00002.safetensors'
        blob = (pin / name).resolve()
        blob.write_bytes(b'x' * len(FILES[name]))
        self.requests.clear()
        self.assertIn('unavailable offline', self.result(action='open')['error'])
        choice = self.result()
        self.assertEqual(choice['remainingBytes'], len(FILES[name]))
        refused = self.result(approval=choice['ticket'], available=len(FILES[name]) - 1)
        self.assertIn('Free space', refused['error'])
        self.assertEqual(self.requests, [])
        repaired, progress = self.outcome(self.start(approval=choice['ticket']))
        self.assertEqual(repaired['pin'], str(pin))
        transfer = [p for p in progress if p['stage'] == 'modelDownload']
        self.assertEqual(transfer[0]['completed'], 0)
        self.assertEqual(transfer[-1]['completed'], len(FILES[name]))
        self.assertEqual({p['total'] for p in transfer}, {len(FILES[name])})
        self.assertEqual(self.requests, [(name, 0, len(FILES[name]))])
        self.assertEqual(blob.read_bytes(), FILES[name])

    def test_cancel_partial_and_resume_with_exact_range(self):
        pin = Path(self.result(approval=self.result()['ticket'])['pin'])
        name = 'model-00001.safetensors'
        blob = (pin / name).resolve()
        blob.unlink()
        self.requests.clear()
        choice = self.result()
        self.pause_name = name
        self.assertEqual(self.result(approval=choice['ticket'], cancelAfterMilliseconds=750),
                         {'error': 'cancelled'})
        partial = blob.parents[1] / '.staging' / pin.name / (blob.name + '.partial')
        self.assertEqual(partial.stat().st_size, 65536)
        self.assertEqual(self.requests, [(name, 0, 65536)])
        self.pause_name = None
        self.requests.clear()
        resume = self.result()
        self.assertEqual(resume['remainingBytes'], len(FILES[name]) - 65536)
        self.assertNotEqual(resume['ticket'], choice['ticket'])
        self.assertEqual(self.result(approval=choice['ticket']), resume)
        self.assertEqual(self.requests, [])
        self.bad_range = True
        result = self.result(approval=resume['ticket'])
        self.assertIn('unexpected status, byte range or length', result['error'])
        self.assertEqual(partial.stat().st_size, 65536)
        self.bad_range = False
        self.requests.clear()
        self.assertEqual(self.result(approval=resume['ticket'])['pin'], str(pin))
        self.assertEqual(self.requests, [(name, 65536, len(FILES[name]) - 65536)])
        self.assertFalse(partial.exists())
        self.assertEqual(blob.read_bytes(), FILES[name])

    def test_offline_import_hugging_face_paths_preserves_source(self):
        cache = self.root / 'old-cache'
        repo = cache / ('models--' + MANIFEST['repo'].replace('/', '--'))
        snapshot = repo / 'snapshots' / MANIFEST['revision']
        snapshot.mkdir(parents=True)
        blobs = repo / 'blobs'
        blobs.mkdir()
        before = {}
        for name, data in FILES.items():
            digest = MANIFEST['files'][name]['digest']
            source = blobs / digest
            source.write_bytes(data)
            before[source] = source.stat()
            (snapshot / name).symlink_to(f'../../blobs/{digest}')
        result = self.result(offline=True, legacyCaches=[str(cache)])
        self.assertIn('pin', result, result)

        pin = Path(result['pin'])
        for name, data in FILES.items():
            self.assertEqual((pin / name).read_bytes(), data)
            source = blobs / MANIFEST['files'][name]['digest']
            after = source.stat()
            self.assertEqual((after.st_ino, after.st_ctime_ns, after.st_mtime_ns, after.st_nlink),
                             (before[source].st_ino, before[source].st_ctime_ns,
                              before[source].st_mtime_ns, before[source].st_nlink))
            self.assertNotEqual(after.st_ino, (pin / name).stat().st_ino)
        self.assertEqual(self.result(action='open')['pin'], str(pin))
        self.assertEqual(self.requests, [])

    def test_reject_unsafe_layout_without_contacting_hub(self):
        self.store.mkdir()
        outside = self.root / 'outside'
        outside.mkdir()
        (self.store / '.locks').symlink_to(outside)
        self.assertIn('redirected path', self.result()['error'])
        self.assertEqual(list(outside.iterdir()), [])
        self.assertEqual(self.requests, [])

    def test_reject_pointer_whose_lexical_target_disagrees_with_file_access(self):
        pin = Path(self.result(approval=self.result()['ticket'])['pin'])
        pointer = pin / 'config.json'
        blob = pointer.resolve()
        outside = self.root / 'outside'
        redirected = outside / 'subdirectory'
        redirected.mkdir(parents=True)
        (outside / blob.name).write_bytes(b'wrong data')
        (blob.parent / 'redirect').symlink_to(redirected)
        pointer.unlink()
        pointer.symlink_to(f'../../blobs/redirect/../{blob.name}')
        self.assertEqual(pointer.read_bytes(), b'wrong data')
        self.requests.clear()
        self.assertIn('redirected path', self.result(action='open')['error'])
        self.assertEqual(self.requests, [])


if __name__ == '__main__':
    if sys.argv[1:2] == ['--python-client']:
        python_client(json.loads(Path(sys.argv[2]).read_text()))
    else:
        unittest.main()
