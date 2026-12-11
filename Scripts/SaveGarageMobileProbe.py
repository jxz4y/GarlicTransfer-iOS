#!/usr/bin/env python3
"""Verify the complete pinned Save Garage editor on a disposable host.
This is a development compatibility gate, not an iOS runtime test.
"""
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import time
import urllib.request
import socket

root = pathlib.Path(sys.argv[1]).resolve()
with tempfile.TemporaryDirectory() as data:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    env = {k: v for k, v in os.environ.items() if not k.startswith(("SAVEGARAGE_", "DT_"))}
    env.update(SAVEGARAGE_DATA=data, SAVEGARAGE_HOST="127.0.0.1",
               SAVEGARAGE_PORT=str(port), SAVEGARAGE_INPROC="1",
               SAVEGARAGE_HTTP="python", SAVEGARAGE_NO_BROWSER="1",
               SAVEGARAGE_NETIFS="1")
    # Bypass the desktop updater bootstrap. Never use a real save or credentials.
    command = [sys.executable, "-c", "import sys; sys.path[:0]=['engine','engine/workers','vendor']; import app; app.main()"]
    with tempfile.TemporaryFile() as log:
        proc = subprocess.Popen(command, cwd=root, env=env, stdout=log, stderr=log)
        try:
            base = f"http://127.0.0.1:{port}"
            for _ in range(60):
                if proc.poll() is not None:
                    raise RuntimeError("Editor process exited")
                try:
                    with urllib.request.urlopen(base + "/api/state", timeout=2) as response:
                        state = json.load(response)
                    break
                except OSError:
                    time.sleep(1)
            else:
                raise RuntimeError("Editor failed to start")
            assert state["version"] == "1.57.0", state.get("version")
            assert not state.get("garlic", {}).get("signedIn")
            with urllib.request.urlopen(base + "/", timeout=5) as response:
                assert response.status == 200
                assert b"Save Garage" in response.read()
            print("Full upstream editor HTTP/UI startup passed on host")
        except Exception:
            log.seek(0)
            print(log.read().decode(errors="replace")[-8000:])
            raise
        finally:
            proc.terminate()
            try:
                proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()
