#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise Gofile upload preflight and request handling without network calls."""

import hashlib
import importlib.util
import io
import os
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ssl
import threading
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock
from zipfile import ZipFile

MODULE = Path(__file__).resolve().parents[1] / '.github/actions/gofile-upload/upload.py'
spec = importlib.util.spec_from_file_location('gofile_upload', MODULE)
uploader = importlib.util.module_from_spec(spec)
spec.loader.exec_module(uploader)


class UploadTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.apk = self.root / 'idroid.apk'
        with ZipFile(self.apk, 'w') as apk:
            apk.writestr('classes.dex', b'fixture')
        self.parts = [self.root / f'{uploader.PREFIX}{i:03}' for i in range(2)]
        for index, part in enumerate(self.parts):
            part.write_bytes(f'part-{index}'.encode())
        (self.root / 'SHA256SUMS.txt').write_text(''.join(
            f'{hashlib.sha256(p.read_bytes()).hexdigest()}  {p.name}\n' for p in self.parts))
        self.summary = self.root / 'summary'

    def files(self):
        return uploader.files_to_upload(self.apk, self.root)

    def test_success_uses_one_folder_and_no_credential_in_arguments(self):
        files = self.files()
        self.assertEqual(files, [self.apk, *self.parts, self.root / 'SHA256SUMS.txt'])
        calls = []
        folder = '3cadc9b4-d712-427c-b6ab-c6f09592736f'

        def fake_curl(command, **kwargs):
            self.assertNotIn('sensitive-token', ' '.join(command))
            self.assertNotIn('--retry', command)
            self.assertEqual(Path(command[command.index('--header') + 1][1:]).stat().st_mode & 0o777, 0o600)
            self.assertEqual(Path(command[command.index('--header') + 1][1:]).read_text(),
                             'Authorization: Bearer sensitive-token\n')
            submitted = Path(command[command.index('--form') + 1].removeprefix('file=@'))
            if calls:
                self.assertEqual(command[command.index('--form-string') + 1], 'folderId=' + folder)
            else:
                self.assertNotIn('--form-string', command)
            response = Path(command[command.index('--output') + 1])
            response.write_text(json.dumps({'status': 'ok', 'data': {'name': submitted.name,
                'size': submitted.stat().st_size, 'parentFolder': folder,
                'downloadPage': 'https://gofile.io/d/testCode'}}))
            calls.append(submitted)
            return subprocess.CompletedProcess(command, 0, stdout='200', stderr='')

        with mock.patch.object(uploader.subprocess, 'run', side_effect=fake_curl), mock.patch('sys.stdout', new=io.StringIO()):
            uploader.upload(files, 'sensitive-token', self.summary)
        self.assertEqual(calls, files)
        self.assertIn('https://gofile.io/d/testCode', self.summary.read_text())
        self.assertNotIn('sensitive-token', self.summary.read_text())

    def test_real_curl_multipart_against_local_tls_server(self):
        key = self.root / 'server.key'
        cert = self.root / 'server.crt'
        subprocess.run(['openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes',
                        '-keyout', str(key), '-out', str(cert), '-days', '1',
                        '-subj', '/CN=localhost', '-addext', 'subjectAltName=DNS:localhost'],
                       check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        files = self.files()
        received = []
        folder = '3cadc9b4-d712-427c-b6ab-c6f09592736f'

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = self.rfile.read(int(self.headers['Content-Length']))
                name = files[len(received)].name
                ok = (self.path == '/uploadfile'
                      and self.headers.get('Authorization') == 'Bearer fixture-token'
                      and f'filename="{name}"'.encode() in body
                      and (len(received) == 0 or folder.encode() in body))
                received.append(ok)
                data = json.dumps({'status': 'ok', 'data': {'name': name,
                    'size': files[len(received)-1].stat().st_size, 'parentFolder': folder,
                    'downloadPage': 'https://gofile.io/d/testCode'}}).encode()
                self.send_response(200 if ok else 400)
                self.send_header('Content-Length', str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        server = ThreadingHTTPServer(('127.0.0.1', 0), Handler)
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            with mock.patch.object(uploader, 'URL', f'https://localhost:{server.server_port}/uploadfile'), \
                 mock.patch.dict(os.environ, {'CURL_CA_BUNDLE': str(cert), 'NO_PROXY': 'localhost'}), \
                 mock.patch('sys.stdout', new=io.StringIO()):
                uploader.upload(files, 'fixture-token', self.summary)
            self.assertEqual(received, [True] * len(files))
        finally:
            server.shutdown()
            thread.join(timeout=5)
            server.server_close()

    def test_bad_checksum_and_missing_part_fail_before_upload(self):
        self.parts[1].write_bytes(b'corrupted')
        with self.assertRaisesRegex(ValueError, 'SHA-256 mismatch'):
            self.files()
        self.parts[1].unlink()
        with self.assertRaisesRegex(ValueError, 'do not match'):
            self.files()

    def test_429_stops_without_retrying(self):
        files = self.files()
        with mock.patch.object(uploader.subprocess, 'run', return_value=subprocess.CompletedProcess([], 22, '429', '')) as run:
            with self.assertRaisesRegex(ValueError, 'HTTP 429'):
                uploader.upload(files, 'token', self.summary)
        self.assertEqual(run.call_count, 1)
        self.assertFalse(self.summary.exists())

    def test_partial_failure_keeps_first_folder_link(self):
        count = 0
        def fake_curl(command, **kwargs):
            nonlocal count
            count += 1
            if count == 2:
                return subprocess.CompletedProcess(command, 22, '429', '')
            path = Path(command[command.index('--form') + 1].removeprefix('file=@'))
            response = Path(command[command.index('--output') + 1])
            response.write_text(json.dumps({'status': 'ok', 'data': {'name': path.name,
                'size': path.stat().st_size, 'parentFolder': '3cadc9b4-d712-427c-b6ab-c6f09592736f',
                'downloadPage': 'https://gofile.io/d/testCode'}}))
            return subprocess.CompletedProcess(command, 0, '200', '')
        with mock.patch.object(uploader.subprocess, 'run', side_effect=fake_curl), mock.patch('sys.stdout', new=io.StringIO()):
            with self.assertRaisesRegex(ValueError, 'HTTP 429'):
                uploader.upload(self.files(), 'token', self.summary)
        self.assertEqual(count, 2)
        self.assertIn('https://gofile.io/d/testCode', self.summary.read_text())
        self.assertIn('idroid.apk', self.summary.read_text())

    def test_bad_or_missing_token_fails_before_request(self):
        with mock.patch.object(uploader.subprocess, 'run') as run:
            for token in ('', 'a\nb'):
                with self.assertRaisesRegex(ValueError, 'GOFILE_API_TOKEN'):
                    uploader.upload(self.files(), token, self.summary)
        run.assert_not_called()

    def test_rejects_invalid_folder_confirmation(self):
        def fake_curl(command, **kwargs):
            path = Path(command[command.index('--form') + 1].removeprefix('file=@'))
            response = Path(command[command.index('--output') + 1])
            response.write_text(json.dumps({'status': 'ok', 'data': {'name': path.name,
                'size': path.stat().st_size, 'parentFolder': '3cadc9b4-d712-427c-b6ab-c6f09592736f',
                'downloadPage': 'https://evil.example/d/testCode'}}))
            return subprocess.CompletedProcess(command, 0, '200', '')
        with mock.patch.object(uploader.subprocess, 'run', side_effect=fake_curl) as run:
            with self.assertRaisesRegex(ValueError, 'Invalid Gofile confirmation'):
                uploader.upload(self.files(), 'token', self.summary)
        self.assertEqual(run.call_count, 1)


if __name__ == '__main__':
    unittest.main()
