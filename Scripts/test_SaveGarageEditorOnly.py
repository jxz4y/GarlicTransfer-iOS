import unittest
from SaveGarageEditorOnly import allowed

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
