"""Ensure the independent fallback retains the application build gates."""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = (ROOT / ".github/workflows/ios.yml").read_text()
FALLBACK = (ROOT / "Scripts/BuildFallbackIPA.sh").read_text()
NAMES = [
    "Verify clean source tree",
    "Verify bundled legal documents match repository",
    "Audit localization resources",
    "Test IPA validation and source generation",
    "Swift core tests",
    "Bundle pinned local PS5 helper",
    "Bundle experimental local helper (opt-in)",
    "Bundle game cover catalogue (optional; no artwork files)",
    "Bundle application license and source notice",
    "Generate Xcode project",
    "Calculate monotonic build number",
    "Prepare pinned embedded Python (developer only)",
    "Build device app without signing",
    "Install embedded Python into developer app before signing",
    "Restore standard PNG icon resources and verify before signing",
    "Ad-hoc sign and package IPA"
]

class FallbackBuildTests(unittest.TestCase):
    def test_shared_steps_match_github(self):
        for name in NAMES:
            with self.subTest(name=name):
                block = WORKFLOW.split("      - name: " + name + "\n", 1)[1].split("\n      - ", 1)[0]
                lines = block.splitlines()
                i = next(i for i, line in enumerate(lines) if line.startswith("        run:"))
                first = lines[i].split("run:", 1)[1].strip()
                expected = "\n".join(line[10:] for line in lines[i+1:] if line.startswith("          ")) if first == "|" else first
                shared = FALLBACK.split("# BEGIN SHARED STEP: " + name + "\n", 1)[1].split("# END SHARED STEP", 1)[0]
                actual = shared.split("set -euo pipefail\n", 1)[1].rsplit("\n)\n", 1)[0]
                self.assertEqual(expected, actual)

    def test_developer_only(self):
        self.assertIn('== developer', FALLBACK)
        self.assertIn('CM_PULL_REQUEST', FALLBACK)
        self.assertIn('unset GARLIC_ACTIONS_READ_TOKEN', FALLBACK)
        self.assertIn('PREPARE=false RELEASE_TYPE=none', FALLBACK)
        config = (ROOT / "codemagic.yaml").read_text()
        self.assertNotIn("publishing:", config)
        self.assertNotIn("triggering:", config)
        self.assertIn("xcode: 26.6", config)
