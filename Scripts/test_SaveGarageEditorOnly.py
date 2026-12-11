import unittest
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
