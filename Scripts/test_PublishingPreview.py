import unittest
from PublishingPreview import validate, history, simulate_history, readme_with_history, START, END

class PublishingPreviewTests(unittest.TestCase):
    def test_short_public_notes(self):
        from PublishingPreview import generated_notes
        notes = generated_notes([
            "Support native resizing of existing game files in original CoW experiment",
            "Require resize-capable experimental helper and update iOS encryption guidance",
            "Add volunteer configuration draft and consented export",
            "Simplify volunteer setup and verify official payload version",
            "Repair candidate routing and reconcile successful promotion reruns",
            "Omit build number from public release titles",
            "ci: internal\nRelease-note: Not a public change.",
            "Internal transport implementation\nRelease-note: Improved PS5 connection reliability.",
            "Another commit\nRelease-note: Improved PS5 connection reliability.",
        ])
        self.assertEqual(notes.splitlines(), [
            "Added experimental resizing of original save files.",
            "Improved volunteer worker setup and configuration.",
            "Improved PS5 connection reliability.",
        ])
        self.assertEqual(generated_notes(["Fix issue 1", "ci: internal"]), "No user-facing changes recorded.")
        self.assertEqual(len(generated_notes([f"Feature {i}\nRelease-note: User change {i}." for i in range(12)]).splitlines()), 6)
        self.assertEqual(generated_notes(["Feature\nRelease-note: <!-- hidden -->"]), "No user-facing changes recorded.")
        self.assertIn("#### What's Changed", history("0.4.24", "526", notes))
        self.assertIn("- Custom maintainer notes", history("0.4.24", "526", "Custom maintainer notes"))

    def test_public_asset_name(self):
        from PublishingPreview import public_ipa_name
        self.assertEqual(public_ipa_name("0.4.23", "503", "stable"), "GarlicTransfer-iOS-0.4.23.ipa")
        self.assertEqual(public_ipa_name("0.4.23", "503", "prerelease"), "GarlicTransfer-iOS-0.4.23-b503.ipa")
        self.assertEqual(public_ipa_name("0.4.24", "504", "stable"), "GarlicTransfer-iOS-0.4.24-b504.ipa")

    def test_newest_first(self):
        first = history("0.4.23", "367", "Initial features")
        second = history("0.4.23", "368", "Fixed grouping", first)
        self.assertIn("### Build 367 - Initial release", second)
        self.assertLess(second.index("### Build 368"), second.index("### Build 367"))
        self.assertIn("Latest build: 368", second)
        for build in ("367", "368"):
            with self.assertRaises(ValueError):
                history("0.4.23", build, "Duplicate", second)

    def test_simulated_history(self):
        result = simulate_history("0.4.23", "373", "Sample final change")
        self.assertLess(result.index("### Build 373"), result.index("### Build 372"))
        self.assertLess(result.index("### Build 372"), result.index("### Build 371 - Initial release"))
        self.assertNotIn("— Initial release", result)
        with self.assertRaises(ValueError):
            simulate_history("0.4.23", "109", "")
        old = "## v0.4.23\nLatest build: 371\n\n### Build 371 — Initial release\n- Old"
        self.assertIn("### Build 371 - Initial release", history("0.4.23", "372", "New", old))

    def test_readme_preservation(self):
        original = "# App\n\nInstructions\n"
        first = history("0.4.23", "367", "Initial")
        readme = readme_with_history(original, "0.4.23", first)
        second = history("0.4.23", "368", "Fixed", first)
        updated = readme_with_history(readme, "0.4.23", second)
        self.assertTrue(updated.startswith(original.rstrip()))
        self.assertEqual(updated.count("### Build 367"), 1)
        self.assertEqual(updated.count(START), 1)
        self.assertEqual(updated.count(END), 1)
        newer = readme_with_history(updated, "0.4.24", history("0.4.24", "369", "Next"))
        self.assertIn("## v0.4.23", newer)

    def test_validation(self):
        validate("0.4.23", "369", "Good")
        for version, build, notes in [("00.4.23","369",""),("0.4.23","107",""),("0.4.23","0369",""),("0.4.23","369","<!-- bad -->")]:
            with self.assertRaises(ValueError):
                validate(version, build, notes)

    def test_first_public_release_migration(self):
        from PublishingPreview import normalize_previous
        body = ("## First Public Release\n\nGarlicTransfer is now available for iPhone and iPad.\n\n"
                "v0.4.24\nLatest build: 529\n\n### What's Changed\n\n- Old notes\n\n"
                "<!-- garlic-source:" + "a"*40 + " -->\n\n"
                "<!-- garlic-promotion-run:123 -->\n"
                "<!-- garlic-update-signature:" + "A"*86 + "== -->\n")
        assets = [{"name": "GarlicTransfer-iOS-0.4.24-b529.ipa"},
                  {"name": "GarlicTransfer-iOS-0.4.24-b529.ipa.sha256",
                   "label": "SHA-256 checksum (build 529, run 122)"}]
        old = normalize_previous(body.replace("\n", "\r\n"), "0.4.24", assets)
        result = history("0.4.24", "530", "New notes", old)
        self.assertIn("### Build 529 - Initial release", result)
        self.assertIn("- Old notes", result)
        self.assertIn("GarlicTransfer is now available", result)
        self.assertNotIn("garlic-update-signature", result)
        with self.assertRaises(ValueError):
            normalize_previous(body, "0.4.24", [])
        with self.assertRaises(ValueError):
            history("0.4.24", "529", "Duplicate", old)
        with self.assertRaises(ValueError):
            history("0.4.24", "530", "New", normalize_previous(body.replace("First Public Release", "Unmanaged"), "0.4.24", assets))
