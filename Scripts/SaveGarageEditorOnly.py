"""Modified Save Garage integration boundary for GarlicTransfer.
Based on Save Garage by NotHGM (https://github.com/NotHGM/save-garage)
This adapter is not an official Save Garage build.
"""
import os
import sys
from pathlib import Path
from urllib.parse import urlsplit
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

READ = frozenset("""
state local-file drafts local-library savedata world teleport/ground completion
completion/reapply trophies items/catalog garments garment-names outfit-art items
modded-looks outfit-editor outfit-editor/export mymods/char story-hair equip
item-code garage/mods garage/partswap wardrobe-check cloud-check
mymods/origwords garage slot stats
""".split())
WRITE = frozenset("""
local-open local-reopen local-close drafts outfit-art outfit-art/remove patch
preview stunt-edits restore outfit-editor/check outfit-editor/import garage/share garage/import
""".split())

def allowed(method, path):
    path = urlsplit(path).path
    if not path.startswith('/api/'):
        return method == 'GET'
    name = path[5:]
    if method == 'GET':
        return name in READ or name.startswith('outfit-art/')
    return method == 'POST' and name in WRITE

def serve(root, data, token, port_file):
    root, data = Path(root).resolve(), Path(data).resolve()
    data.mkdir(parents=True, exist_ok=True)
    if len(token) < 32:
        raise ValueError('Session token too short')
    server = ThreadingHTTPServer(('127.0.0.1', 0), BaseHTTPRequestHandler)
    port = server.server_address[1]
    try:
        os.environ.update(SAVEGARAGE_DATA=str(data), SAVEGARAGE_HOST='127.0.0.1',
                          SAVEGARAGE_ALLOW='127.0.0.0/8', SAVEGARAGE_PORT=str(port),
                          SAVEGARAGE_TOKEN=token, SAVEGARAGE_HTTP='python',
                          SAVEGARAGE_NO_BROWSER='1')
        sys.path[:0] = [str(root / p) for p in ('engine', 'engine/workers', 'vendor')]
        import app
        class EditorHandler(app.H):
            def do_GET(self):
                if not allowed('GET', self.path):
                    return self._send(403, {'error':'editor_only'})
                return super().do_GET()
            def do_POST(self):
                if not allowed('POST', self.path):
                    return self._send(403, {'error':'editor_only'})
                return super().do_POST()
        server.RequestHandlerClass = EditorHandler
        app.SRV['s'] = server
        Path(port_file).write_text(str(port), encoding='ascii')
        server.serve_forever()
    finally:
        server.server_close()

if __name__ == '__main__':
    serve(*sys.argv[1:])
