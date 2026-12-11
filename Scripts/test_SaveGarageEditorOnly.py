import unittest
import subprocess
import sys
from pathlib import Path
from email.message import Message
from SaveGarageEditorOnly import allowed, request_origin_allowed, LOCAL_CSP

class EditorBoundaryTests(unittest.TestCase):
    def test_editor_routes(self):
        for path in ('state','world','garage','outfit-editor','local-file'):
            self.assertTrue(allowed('GET','/api/'+path+'?file=SARC0001'))
        for path in ('local-open','patch','restore','drafts','garage/import'):
            self.assertTrue(allowed('POST','/api/'+path))
    def test_other_systems_denied(self):
        for path in ('pair','discover','download','upload','signin','signout','worker/settings','update/install','quit','network','local-enc/open','xbox/cloud','platform/open','key-check','models3d'):
            for method in ('GET','POST'):
                self.assertFalse(allowed(method,'/api/'+path))
        self.assertFalse(allowed('POST','/index.html'))

    def test_exact_loopback_origin(self):
        def headers(host, origin=None):
            h = Message()
            h['Host'] = host
            if origin is not None:
                h['Origin'] = origin
            return h
        self.assertTrue(request_origin_allowed(headers('127.0.0.1:12345'), 12345))
        self.assertTrue(request_origin_allowed(headers('127.0.0.1:12345', 'http://127.0.0.1:12345'), 12345))
        for host, origin in (
            ('localhost:12345', None),
            ('127.0.0.1:12346', None),
            ('127.0.0.1:12345', 'http://127.0.0.1:12346'),
            ('127.0.0.1:12345', 'https://127.0.0.1:12345'),
            ('127.0.0.1:12345', 'https://example.invalid'),
            ('127.0.0.1:12345', 'null'),
        ):
            self.assertFalse(request_origin_allowed(headers(host, origin), 12345))
        h = headers('127.0.0.1:12345')
        h['Host'] = '127.0.0.1:12345'
        self.assertFalse(request_origin_allowed(h, 12345))
        h = headers('127.0.0.1:12345', 'http://127.0.0.1:12345')
        h['Origin'] = 'http://127.0.0.1:12345'
        self.assertFalse(request_origin_allowed(h, 12345))

    def test_malformed_request_targets(self):
        for target in ('https://127.0.0.1/api/state', '//127.0.0.1/api/state',
                       '/api/state#fragment', 'api/state', '//[invalid'):
            self.assertFalse(allowed('GET', target))

    def test_additional_policy_blocks_remote_resources(self):
        self.assertIn("connect-src 'self'", LOCAL_CSP)
        self.assertIn("frame-src 'none'", LOCAL_CSP)
        self.assertIn("form-action 'none'", LOCAL_CSP)
        self.assertIn("object-src 'none'", LOCAL_CSP)
        self.assertNotIn("https:", LOCAL_CSP)
        self.assertNotIn("http:", LOCAL_CSP)

    def test_ambiguous_static_and_api_paths_are_denied(self):
        for target in ('/api', '/api%2fquit', '/api/../api/state',
                       '/api//state', '/api/sta\x09te', '/api\\quit', '/ui/../index.html'):
            self.assertFalse(allowed('GET', target), target)

    def test_offline_guard_in_disposable_interpreter(self):
        # Hooks cannot be removed. Never install this in the test runner.
        script = """
import os, socket, subprocess
from SaveGarageEditorOnly import install_offline_guard
with socket.socket() as listener:
    listener.bind(('127.0.0.1', 0))
    listener.listen()
    install_offline_guard()
    actions = [
        lambda: socket.getaddrinfo('example.invalid', 443),
        lambda: socket.socket().connect(('127.0.0.1', 1)),
        lambda: socket.socket().bind(('0.0.0.0', 0)),
        lambda: socket.socket(socket.AF_INET, socket.SOCK_DGRAM).sendto(b'x', ('127.0.0.1', 1)),
        lambda: subprocess.Popen(['not-a-real-command']),
        lambda: os.system('exit 0'),
        lambda: os._exit(9),
    ]
    for action in actions:
        try:
            action()
        except PermissionError:
            pass
        else:
            raise AssertionError('Operation was not blocked')
"""
        subprocess.run([sys.executable, '-c', script],
                       cwd=Path(__file__).resolve().parent, check=True, timeout=10)
