#!/usr/bin/env python3
"""Read-only planning of a same-tag release and README changelog."""
import base64
import json
import os
import re
import subprocess
from pathlib import Path

VERSION = re.compile(r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)")
START = "<!-- garlic-release-history:start -->"
END = "<!-- garlic-release-history:end -->"
ENTRY = re.compile(r"^### Build ([1-9][0-9]*)(?: [-—] Initial release)?$", re.M)

def gh(path):
    result = subprocess.run(["gh", "api", path], capture_output=True, text=True, check=True, timeout=30)
    return json.loads(result.stdout)

def validate(version, build, notes):
    if not VERSION.fullmatch(version) or len(version) > 29 or not re.fullmatch(r"[1-9][0-9]{2,8}", build) or int(build) < 108:
        raise ValueError("Invalid version or build number")
    if len(notes.encode()) > 4000 or "<!--" in notes or "-->" in notes:
        raise ValueError("Invalid release notes")

def public_ipa_name(version, build, kind):
    if kind == "stable" and version == "0.4.23":
        return f"GarlicTransfer-iOS-{version}.ipa"
    return f"GarlicTransfer-iOS-{version}-b{build}.ipa"

def bullets(notes):
    lines = []
    for line in notes.splitlines():
        line = re.sub(r"^\s*[-*]\s+", "", line).strip()
        if line:
            # Treat notes as plain text, not structural Markdown or HTML.
            line = line.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;").replace("[", r"\[").replace("]", r"\]")
            lines.append("- " + line)
    return "\n".join(lines) or "- Maintenance and stability improvements."

def generated_notes(messages):
    """Only explicit public notes and reviewed user-facing commit summaries."""
    ignored = r"^(docs|ci|chore|merge|test|build)(?:[(: ]|$)|\[skip ci\]"
    reviewed = {
        "support native resizing of existing game files in original cow experiment": "Added experimental resizing of original save files.",
        "add verified official volunteer payload transport and receipt policy": "Added official GarlicSaves volunteer worker support.",
        "add volunteer consent ui and protect personal jobs from worker conflicts": "Protected personal save jobs from volunteer worker conflicts.",
        "add dedicated volunteer worker deployment logs": "Added volunteer worker activity logs.",
        "add volunteer configuration draft and consented export": "Improved volunteer worker setup and configuration.",
        "add experimental consent-based volunteer ftp configuration": "Improved volunteer worker setup and configuration.",
        "support first-time volunteer worker setup with generated key": "Improved volunteer worker setup and configuration.",
        "simplify volunteer setup and verify official payload version": "Improved volunteer worker setup and configuration.",
        "add volunteer setup guide and in-app official key page": "Improved volunteer worker setup and configuration.",
        "verify oracle authorization against the server": "Improved GarlicSaves authorization checks.",
        "hide redundant oracle authorization status": "Simplified GarlicSaves authorization status.",
        "add validated volunteer configuration text editor": "Improved volunteer worker setup and configuration.",
        "restore default supporter card for unauthorized accounts": "Fixed supporter card display.",
        "fix save grouping": "Fixed save grouping.",
    }
    lines, seen = [], set()
    for message in messages:
        parts = message.splitlines()
        first = parts[0].strip() if parts else ""
        if not first or re.search(ignored, first, re.I):
            continue
        first = re.sub(r"^(?:feat|fix|perf|refactor)(?:\([^)]*\))?:\s*", "", first, flags=re.I)
        # Future feature commits can supply a maintainer-written Release-note:
        # trailer. Unreviewed commit subjects must never become public copy.
        candidates = [line.strip()[len("Release-note:"):].strip() for line in parts[1:]
                      if line.strip().lower().startswith("release-note:")]
        if not candidates and first.lower() in reviewed:
            candidates = [reviewed[first.lower()]]
        for note in candidates:
            if not note or len(note) > 120 or "<!--" in note or "-->" in note:
                continue
            key = note.rstrip(".").casefold()
            if key not in seen:
                seen.add(key)
                lines.append(note)
            if len(lines) == 6:
                return "\n".join(lines)
    return "\n".join(lines) or "No user-facing changes recorded."

def normalize_previous(previous, version, assets):
    """Recognize the signed first-public-release layout, not arbitrary notes."""
    previous = previous.replace("\r\n", "\n")
    legacy = re.fullmatch(
        r"## First Public Release\n\n([^\n]+)\n\nv" + re.escape(version)
        + r"\nLatest build: ([1-9][0-9]*)\n\n### What's Changed\n\n"
        + r"((?:- [^\n]+\n)+)\n<!-- garlic-source:[a-f0-9]{40} -->\n\n"
        + r"<!-- garlic-promotion-run:([1-9][0-9]*) -->\n"
        + r"<!-- garlic-update-signature:[A-Za-z0-9+/]{86}== -->\n?",
        previous)
    if legacy:
        intro, old_build, notes, _ = legacy.groups()
        name = public_ipa_name(version, old_build, "stable")
        # Promotion run and preparation run are distinct; require the exact
        # build and a complete recognized asset pair, not equality of run IDs.
        pairs = [a for a in assets if a.get("name") == name + ".sha256"
                 and re.fullmatch(r"SHA-256 checksum \(build " + old_build + r", run [1-9][0-9]*\)", a.get("label") or "")]
        images = [a for a in assets if a.get("name") == name]
        if len(pairs) != 1 or len(images) != 1:
            raise ValueError("First public release asset history mismatch; review manually")
        return (f"## v{version}\nLatest build: {old_build}\n\n"
                f"### Build {old_build} - Initial release\n{intro}\n\n"
                f"#### What's Changed\n\n{notes.rstrip()}")
    return previous

def history(version, build, notes, previous=""):
    entries = list(ENTRY.finditer(previous))
    if previous.strip() and not entries:
        raise ValueError("Existing release description is not managed; review manually")
    if entries and int(build) <= max(int(x.group(1)) for x in entries):
        raise ValueError("Build must increase within the selected version")
    tail = previous[entries[0].start():].strip() if entries else ""
    tail = re.sub(r"(?m)^(### Build [0-9]+) — Initial release$", r"\1 - Initial release", tail)
    suffix = "" if entries else " - Initial release"
    return f"## v{version}\nLatest build: {build}\n\n### Build {build}{suffix}\n#### What\'s Changed\n\n{bullets(notes)}" + ("\n\n" + tail if tail else "")

def simulate_history(version, build, notes):
    """Three synthetic builds, with the same formatter used for real history."""
    n = int(build)
    if n < 110:
        raise ValueError("Multi-build preview requires build 110 or higher")
    first = history(version, str(n - 2), "Sample: Initial release")
    second = history(version, str(n - 1), "Sample: Improved save grouping", first)
    return history(version, build, notes or "Sample: Updated queue display", second)

def readme_with_history(readme, version, text):
    if readme.count(START) != readme.count(END) or readme.count(START) > 1:
        raise ValueError("Malformed README history markers")
    if START not in readme:
        return readme.rstrip() + f"\n\n## Release History\n\n{START}\n{text}\n{END}\n"
    prefix, block = readme.split(START)
    previous, suffix = block.split(END)
    if not previous.startswith("\n"):
        raise ValueError("Malformed history")
    # Version sections are isolated from build headings; retain other versions.
    sections = re.split(r"(?m)(?=^## v[0-9]+\.[0-9]+\.[0-9]+(?:-beta\.[1-9][0-9]*)?$)", previous.strip())
    retained = [s.strip() for s in sections if s.strip() and not s.startswith(f"## v{version}\n")]
    return prefix + START + "\n" + "\n\n".join([text] + retained) + "\n" + END + suffix

def plan_release(repo, sha, kind, version, build, notes, update_readme, simulated=False, fetch=gh):
    """Read-only plan shared by preview and packaged-IPA rehearsal."""
    if kind not in ("stable", "prerelease"):
        raise ValueError("Invalid release type")
    validate(version, build, notes)
    if not re.fullmatch(r"[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+", repo) or not re.fullmatch(r"[a-f0-9]{40}", sha):
        raise ValueError("Invalid repository or source commit")
    releases = fetch(f"repos/{repo}/releases?per_page=100")
    if not isinstance(releases, list) or len(releases) >= 100:
        raise ValueError("Incomplete release history; review manually")
    tag = f"v{version}"
    if kind == "prerelease":
        refs = fetch(f"repos/{repo}/git/matching-refs/tags/{tag}-beta.")
        used = [int(m.group(1)) for r in refs if (m := re.fullmatch(re.escape("refs/tags/" + tag) + r"-beta\.([1-9][0-9]*)", r["ref"]))]
        # Include draft/release tags even when a ref has not yet been created.
        used += [int(m.group(1)) for r in releases if (m := re.fullmatch(re.escape(tag) + r"-beta\.([1-9][0-9]*)", r["tag_name"]))]
        tag += "-beta." + str(max(used, default=0) + 1)
    elif not simulated:
        for release in releases:
            old_tag = release["tag_name"]
            if not release.get("draft") and not release.get("prerelease") and old_tag.startswith("v") and VERSION.fullmatch(old_tag[1:]):
                if tuple(map(int, old_tag[1:].split("."))) > tuple(map(int, version.split("."))):
                    raise ValueError("Stable version must not be lower than the current published version")
    current = next((r for r in releases if r["tag_name"] == tag), None)
    if current:
        if current.get("immutable") or current.get("draft") or bool(current.get("prerelease")) != (kind == "prerelease"):
            raise ValueError("Existing release is immutable, draft or of a different type")
        for asset in current.get("assets", []):
            match = re.fullmatch(r"SHA-256 checksum \(build ([1-9][0-9]*), run [1-9][0-9]*\)", asset.get("label") or "")
            if match and int(build) <= int(match.group(1)):
                raise ValueError("Build must increase within the selected version")
    if simulated and (current or kind != "stable"):
        raise ValueError("Multi-build simulation requires an unused stable tag")
    previous = (current or {}).get("body") or ""
    if not notes.strip() and not simulated:
        # For a new version compare with the last managed published stable
        # release; do not repeat recent commits from the previous version.
        prior = previous
        if not current:
            candidates = [r for r in releases if not r.get("draft") and not r.get("prerelease")
                          and re.search(r"<!-- garlic-source:[a-f0-9]{40} -->", r.get("body") or "")]
            if candidates:
                prior = max(candidates, key=lambda r: r.get("published_at") or "")["body"]
        previous_sha = re.search(r"<!-- garlic-source:([a-f0-9]{40}) -->", prior)
        if previous_sha:
            comparison = fetch(f"repos/{repo}/compare/{previous_sha.group(1)}...{sha}")
            if comparison.get("status") not in ("ahead", "identical") or comparison.get("total_commits", 0) > len(comparison.get("commits", [])):
                raise ValueError("Incomplete or divergent commit comparison; supply custom notes")
            commits = comparison["commits"]
        else:
            commits = fetch(f"repos/{repo}/commits?sha={sha}&per_page=20")
        notes = generated_notes(c["commit"]["message"] for c in commits)
    if current and kind == "stable":
        previous = normalize_previous(previous, version, current.get("assets", []))
    previous = previous.replace("\r\n", "\n")
    previous = re.sub(r"(?m)^<!-- garlic-source:[a-f0-9]{40} -->\n?", "", previous)
    previous = re.sub(r"(?m)^<!-- garlic-promotion-run:[1-9][0-9]* -->\n?", "", previous)
    previous = re.sub(r"(?m)^<!-- garlic-update-signature:[A-Za-z0-9+/]{86}== -->\n?", "", previous)
    section = tag[1:]
    description = simulate_history(version, build, notes) if simulated else history(section, build, notes, previous)
    description += f"\n\n<!-- garlic-source:{sha} -->\n"
    readme = fetch(f"repos/{repo}/contents/README.md?ref=main")
    original = base64.b64decode(readme["content"]).decode("utf-8")
    updated = readme_with_history(original, section, description) if update_readme else original
    return {"tag": tag, "current": current, "description": description, "readme": updated,
            "readme_original": original, "readme_sha": readme.get("sha"), "notes": notes,
            "name": public_ipa_name(version, build, kind)}

def main():
    version = os.environ.get("PUBLISH_VERSION", "")
    build = os.environ.get("PUBLISH_BUILD", "")
    notes = os.environ.get("RELEASE_NOTES", "")
    kind = os.environ["RELEASE_TYPE"]
    repo, sha = os.environ["GITHUB_REPOSITORY"], os.environ["GITHUB_SHA"]
    simulated = os.environ.get("PREVIEW_MULTIPLE_BUILDS") == "true"
    plan = plan_release(repo, sha, kind, version, build, notes, os.environ.get("UPDATE_README") == "true", simulated)
    out = Path("publishing-preview")
    out.mkdir(exist_ok=True)
    (out / "release-description.md").write_text(plan["description"], encoding="utf-8")
    (out / "README.md").write_text(plan["readme"], encoding="utf-8")
    name = plan["name"]
    summary = f'# Read-only publishing preview\n\nTag: {plan["tag"]}\n\nSource: {sha}\n\nPlanned assets: {name}, {name}.sha256\n\nNo release, tag, asset or README was modified.\n\n' + plan["description"]
    if simulated:
        summary = summary.replace("# Read-only publishing preview\n", "# Read-only publishing preview\n\n**Simulation: older builds are fictional examples.**\n", 1)
    (out / "summary.md").write_text(summary, encoding="utf-8")
    with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as f:
        f.write(summary)

if __name__ == "__main__":
    try:
        main()
    except (ValueError, OSError, KeyError, subprocess.SubprocessError) as exc:
        raise SystemExit("Publishing preview failed; review inputs and release history. No changes were published.") from exc
