"""Modified Save Garage integration boundary for GarlicTransfer.
Based on Save Garage by NotHGM (https://github.com/NotHGM/save-garage)
This adapter is not an official Save Garage build.
"""
import os
import re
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

# An additional policy, intersected with the upstream CSP rather than replacing
# its script hashes or other restrictions. Native WebView restrictions are
# still required, including for top-level navigation.
LOCAL_CSP = (
    "default-src 'self'; connect-src 'self'; "
    "script-src 'self' 'unsafe-inline' 'unsafe-eval' blob:; "
    "style-src 'self' 'unsafe-inline'; img-src 'self' data: blob:; "
    "font-src 'self' data:; media-src 'self' blob:; "
    "worker-src 'self' blob:; frame-src 'none'; object-src 'none'; "
    "base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
)

def request_origin_allowed(headers, port):
    authority = f'127.0.0.1:{port}'
    return (headers.get_all('Host', []) == [authority]
            and headers.get_all('Origin', []) in ([], ['http://' + authority]))

# CPython audit hooks cover ordinary Python networking and process APIs.
# This is defense in depth, not an OS sandbox or protection against arbitrary
# native code. The embedded engine and every extension must still be reviewed.
BLOCKED_EVENTS = frozenset((
    'socket.connect', 'socket.sendto', 'socket.sendmsg', 'socket.bind',
    'socket.getaddrinfo', 'socket.gethostbyname', 'socket.gethostbyaddr',
    'socket.getnameinfo', 'subprocess.Popen', 'os.system', 'os.exec',
    'os.posix_spawn', 'os.fork', 'os.forkpty', 'os.kill', 'os.killpg',
    'os.startfile', 'os.startfile/2', 'pty.spawn',
))

def reject_host_exit(*args, **kwargs):
    raise PermissionError('Editor cannot terminate the host')

def install_offline_guard():
    def audit(event, args):
        if event in BLOCKED_EVENTS:
            raise PermissionError('Editor network or process operation denied')
    sys.addaudithook(audit)
    # os._exit does not emit an audit event. Never let the editor call it.
    os._exit = reject_host_exit

def allowed(method, path):
    if not isinstance(path, str) or any(ord(c) < 32 or ord(c) == 127 for c in path):
        return False
    try:
        target = urlsplit(path)
    except ValueError:
        return False
    if (not path.startswith('/') or path.startswith('//')
            or target.scheme or target.netloc or target.fragment):
        return False
    path = target.path
    if '\\' in path or '%' in path or '//' in path or any(p in ('.', '..') for p in path.split('/')):
        return False
    if path == '/api':
        return False
    if not path.startswith('/api/'):
        return method == 'GET'
    name = path[5:]
    if method == 'GET':
        return name in READ or name.startswith('outfit-art/')
    return method == 'POST' and name in WRITE

def serve(root, data, token, port_file):
    root, data = Path(root).resolve(), Path(data).resolve()
    data.mkdir(parents=True, exist_ok=True)
    if not re.fullmatch(r'[A-Za-z0-9_-]{32,128}', token):
        raise ValueError('Invalid editor session token')
    if 'app' in sys.modules:
        raise RuntimeError('Editor engine already imported outside this session')
    server = ThreadingHTTPServer(('127.0.0.1', 0), BaseHTTPRequestHandler)
    port = server.server_address[1]
    try:
        for key in tuple(os.environ):
            if key.startswith(('SAVEGARAGE_', 'DT_')):
                del os.environ[key]
        os.environ.update(SAVEGARAGE_DATA=str(data), SAVEGARAGE_HOST='127.0.0.1',
                          SAVEGARAGE_ALLOW='127.0.0.0/8', SAVEGARAGE_PORT=str(port),
                          SAVEGARAGE_TOKEN=token, SAVEGARAGE_HTTP='python',
                          SAVEGARAGE_NO_BROWSER='1', SAVEGARAGE_NETIFS='1')
        install_offline_guard()
        sys.path[:0] = [str(root / p) for p in ('engine', 'engine/workers', 'vendor')]
        import app
        if app.TOKEN != token or app.PORT != port or app.DATA.resolve() != data:
            raise RuntimeError('Editor engine session configuration mismatch')
        if app.G.key or app.ACCOUNT.get('signin'):
            raise RuntimeError('Editor data must not contain hosted credentials')
        class EditorHandler(app.H):
            def end_headers(self):
                # A second CSP header applies in addition to upstream's policy.
                self.send_header('Content-Security-Policy', LOCAL_CSP)
                self.send_header('Referrer-Policy', 'no-referrer')
                super().end_headers()
            def permitted(self, method):
                return (request_origin_allowed(self.headers, port)
                        and allowed(method, self.path))
            def do_GET(self):
                if not self.permitted('GET'):
                    return self._send(403, {'error':'editor_only'})
                return super().do_GET()
            def do_POST(self):
                if not self.permitted('POST'):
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
