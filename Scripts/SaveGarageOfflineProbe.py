#!/usr/bin/env python3
"""Authenticated editor-only host smoke test, no real saves or credentials."""
import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import time
import urllib.request
import urllib.error

root = Path(sys.argv[1]).resolve()
adapter = Path(__file__).with_name('SaveGarageEditorOnly.py')
with tempfile.TemporaryDirectory() as tmp:
    data = Path(tmp) / 'data'
    port_file = Path(tmp) / 'port'
    token = secrets.token_urlsafe(32)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('SAVEGARAGE_', 'DT_'))}
    proc = subprocess.Popen([sys.executable, str(adapter), str(root), str(data), token, str(port_file)], env=env)
    try:
        for _ in range(100):
            if proc.poll() is not None:
                raise RuntimeError('Offline editor exited')
            if port_file.is_file() and port_file.read_text().strip().isdigit():
                break
            time.sleep(.1)
        else:
            raise RuntimeError('Offline editor failed to start')
        base = 'http://127.0.0.1:' + port_file.read_text().strip()
        opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
        def request(path, authenticated=True, origin=None, body=None):
            headers = {'X-SaveGarage-Token': token} if authenticated else {}
            if origin is not None:
                headers['Origin'] = origin
            if body is not None:
                headers['Content-Type'] = 'application/json'
            return opener.open(urllib.request.Request(base + path, data=body, headers=headers), timeout=5)
        def denied(path, **kwargs):
            try:
                with request(path, **kwargs):
                    raise AssertionError('Unexpected allowed request: ' + path)
            except urllib.error.HTTPError as error:
                assert error.code == 403, (path, error.code)
        denied('/api/state', authenticated=False)
        denied('/api/state', origin='https://example.invalid')
        denied('/api/quit', body=b'{}')
        denied('/api/signin', body=b'{}')
        denied('/api/models3d')
        with request('/api/state') as response:
            state = json.load(response)
            assert state['version'] == '1.57.0'
            assert not state.get('garlic', {}).get('signedIn')
        with request('/') as response:
            assert response.status == 200
            assert any("connect-src 'self'" in p for p in response.headers.get_all('Content-Security-Policy', []))
        print('Authenticated offline editor adapter started on host')
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()
