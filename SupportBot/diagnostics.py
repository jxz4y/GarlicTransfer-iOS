"""Local deterministic support analysis. Never echoes or retains submitted logs."""
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MAX_LOG = 256 * 1024
CODE = re.compile(r"\bGT-[A-Z]+-\d{3}\b", re.I)
def load_catalog():
    data = json.loads((ROOT / "App/Resources/DiagnosticCatalog.json").read_text(encoding="utf-8"))
    if data["schema"] != 1:
        raise ValueError("Unsupported catalog schema")
    entries = data["entries"]
    result = {}
    for entry in entries:
        code = entry["code"]
        if not CODE.fullmatch(code) or code in result or entry["severity"] not in ("WARNING", "ERROR"):
            raise ValueError("Invalid diagnostic catalog")
        if not all(entry[k] for k in ("title", "meaning", "recovery", "match")):
            raise ValueError("Incomplete diagnostic catalog")
        result[code] = entry
    return result

CATALOG = load_catalog()

def analyze(data: bytes):
    if len(data) > MAX_LOG:
        raise ValueError("Log exceeds 256 KiB")
    text = data.decode("utf-8-sig").casefold()
    explicit = {c.upper() for c in CODE.findall(text)}
    found = []
    for code, entry in CATALOG.items():
        if code in explicit:
            found.append((code, "Recorded code"))
        elif any(phrase.casefold() in text for phrase in entry["match"]):
            found.append((code, "Legacy text match"))
    return found

def explanation(code):
    item = CATALOG.get(code.strip().upper())
    if not item:
        return "Unknown diagnostic code. Check the app build and request developer review."
    return (f"**{item['code']} — {item['title']}** ({item['severity']})\n"
            f"{item['meaning']}\n**Next step:** {item['recovery']}")

def summary(data):
    found = analyze(data)
    if not found:
        return "No catalog entries matched. This does not mean there is no error. Developer review required."
    lines = [f"**{code}** ({source}) — {CATALOG[code]['title']}\n{CATALOG[code]['recovery']}"
             for code, source in found[:6]]
    if len(found) > 6:
        lines.append(f"{len(found)-6} more matches. Use /error with individual codes.")
    lines.append("Matches are diagnostic hints, not a confirmed root cause. No raw log text is repeated.")
    return "\n\n".join(lines)

def report(data):
    found = analyze(data)
    codes = ", ".join(code for code, _ in found) or "None recognized"
    return ("**GarlicTransfer support report**\n"
            "App version/build: [fill in]\nDevice/OS: [fill in]\n"
            "Operation/backend: [fill in]\nPS5 firmware (if relevant): [fill in]\n"
            "Issue and last action: [fill in]\n"
            f"Catalog matches: {codes}\n"
            "Attach a reviewed, sanitized diagnostic report if needed. Do not include tokens, saves or private identifiers.")
