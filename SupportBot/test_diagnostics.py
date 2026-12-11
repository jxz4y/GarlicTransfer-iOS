import unittest
from diagnostics import CATALOG, MAX_LOG, analyze, explanation, summary, report

class DiagnosticTests(unittest.TestCase):
    def test_all_catalog_entries(self):
        for code, entry in CATALOG.items():
            self.assertIn((code, "Recorded code"), analyze(code.encode()))
            for phrase in entry["match"]:
                self.assertIn((code, "Legacy text match"), analyze(phrase.encode()))
            self.assertIn(code, explanation(code.lower()))
    def test_no_generic_guesses(self):
        self.assertEqual(analyze(b"Failed. Connection timed out. GT-EDIT-001"), [])
        self.assertIn("No catalog entries matched", summary(b"unknown"))
    def test_privacy(self):
        secret = "worker_key=VERY_PRIVATE_VALUE 192.168.1.4 @everyone"
        log = ("GT-JB-003 " + secret).encode()
        for output in (summary(log), report(log), explanation(secret)):
            self.assertNotIn("VERY_PRIVATE_VALUE", output)
            self.assertNotIn("192.168.1.4", output)
            self.assertNotIn("@everyone", output)
    def test_bounded_input(self):
        with self.assertRaises(ValueError):
            analyze(b"x" * (MAX_LOG+1))
        with self.assertRaises(UnicodeError):
            analyze(b"\xff")
    def test_deduplication(self):
        self.assertEqual(analyze(b"GT-JB-003 GT-JB-003"), [("GT-JB-003", "Recorded code")])

if __name__ == "__main__":
    unittest.main()
