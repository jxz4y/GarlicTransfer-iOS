"""Fetch only the checksum-verified helper for the exact developer push."""
import hashlib
import io
import json
import os
import re
import stat
import sys
import urllib.error
import urllib.parse
import urllib.request
import zipfile
from pathlib import Path

REPO = "jxz4y/GarlicTransfer-iOS"
BASE = "https://api.github.com/repos/" + REPO
LIMIT = 4 * 1024 * 1024
FILES = (
    "garlic-local-worker-experimental.elf",
    "garlic-local-worker-experimental.json",
    "garlic-local-worker-experimental-LICENSE.txt",
    "garlic-local-worker-experimental-source.txt",
)

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None

def read_limited(response):
    data = response.read(LIMIT + 1)
    if len(data) > LIMIT:
        raise ValueError("Response exceeds helper limit")
    return data

def api(path, token, redirect=False):
    req = urllib.request.Request(BASE + path, headers={
        "Accept": "application/vnd.github+json",
        "Authorization": "Bearer " + token,
        "X-GitHub-Api-Version": "2022-11-28",
        "User-Agent": "GarlicTransfer-CI-fallback",
    })
    try:
        with urllib.request.build_opener(NoRedirect()).open(req, timeout=30) as response:
            if redirect:
                raise ValueError("Expected signed storage redirect")
            return json.loads(read_limited(response))
    except urllib.error.HTTPError as error:
        if not redirect or error.code != 302:
            raise RuntimeError("GitHub helper API request failed: HTTP " + str(error.code)) from None
        location = error.headers.get("Location", "")
        parsed = urllib.parse.urlsplit(location)
        if parsed.scheme != "https" or not parsed.hostname or parsed.username or parsed.password:
            raise ValueError("Invalid GitHub storage redirect")
        # Storage request never receives the GitHub token.
        try:
            with urllib.request.urlopen(location, timeout=60) as response:
                return read_limited(response)
        except (OSError, ValueError):
            raise RuntimeError("Helper artifact storage download failed") from None

def extract(blob, target):
    with zipfile.ZipFile(io.BytesIO(blob)) as archive:
        result = {}
        for name in FILES:
            matches = [info for info in archive.infolist() if info.filename == name]
            if len(matches) != 1:
                raise ValueError("Missing or duplicate helper file")
            info = matches[0]
            if info.is_dir() or stat.S_ISLNK(info.external_attr >> 16) or not 0 < info.file_size <= 2 * 1024 * 1024:
                raise ValueError("Invalid helper file")
            result[name] = archive.read(info)
    elf = result[FILES[0]]
    manifest = json.loads(result[FILES[1]])
    if not (elf.startswith(b"\x7fELF") and 4096 < len(elf) < 2 * 1024 * 1024
            and manifest["bytes"] == len(elf) and manifest["sha256"] == hashlib.sha256(elf).hexdigest()):
        raise ValueError("Helper manifest verification failed")
    target.mkdir(parents=True, exist_ok=False)
    for name, data in result.items():
        (target / name).write_bytes(data)

def main(sha, target):
    if not re.fullmatch(r"[0-9a-f]{40}", sha):
        raise ValueError("Invalid source commit")
    token = os.environ.get("GARLIC_ACTIONS_READ_TOKEN", "")
    if not token:
        raise ValueError("Configure the read-only Actions token in Codemagic")
    query = urllib.parse.urlencode({"branch": "developer", "event": "push", "head_sha": sha, "per_page": 20})
    runs = api("/actions/workflows/ios.yml/runs?" + query, token)["workflow_runs"]
    matching = [r for r in runs if r["head_sha"] == sha and r["head_branch"] == "developer"
                and r["event"] == "push" and r["head_repository"]["full_name"] == REPO]
    if len(matching) != 1:
        raise ValueError("Expected one matching GitHub developer push")
    run = matching[0]
    jobs = api(f"/actions/runs/{run['id']}/jobs?per_page=100", token)["jobs"]
    if not any(j["name"] == "native-helper" and j["conclusion"] == "success" for j in jobs):
        raise ValueError("Matching native helper has not passed")
    assets = api(f"/actions/runs/{run['id']}/artifacts?per_page=100", token)["artifacts"]
    matches = [a for a in assets if a["name"] == "experimental-local-helper" and not a["expired"]]
    if len(matches) != 1:
        raise ValueError("Matching helper artifact unavailable")
    asset = matches[0]
    digest = asset.get("digest", "")
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", digest) or not 0 < asset["size_in_bytes"] <= LIMIT:
        raise ValueError("Invalid helper artifact metadata")
    blob = api(f"/actions/artifacts/{asset['id']}/zip", token, redirect=True)
    if len(blob) != asset["size_in_bytes"] or "sha256:" + hashlib.sha256(blob).hexdigest() != digest:
        raise ValueError("Helper artifact checksum or size mismatch")
    extract(blob, target)
    print(run["run_number"])

if __name__ == "__main__":
    main(sys.argv[1], Path(sys.argv[2]))
