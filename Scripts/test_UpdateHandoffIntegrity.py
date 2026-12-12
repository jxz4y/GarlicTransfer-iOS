"""Source regression guard for the iOS-only handoff and its shared verifier."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class UpdateHandoffIntegrityTests(unittest.TestCase):
    def test_cached_file_is_reverified_before_signer_and_share_handoff(self):
        updates = (ROOT / "App/AppUpdatesView.swift").read_text()
        handoff = updates.split("    func openSigningApp(", 1)[1].split("    func download(", 1)[0]
        self.assertLess(handoff.index("receipt.verify()"), handoff.index("open(receipt.file)"))
        self.assertLess(handoff.index("Task.checkCancellation()"), handoff.index("open(receipt.file)"))
        self.assertIn('Button {openNativeSigner(latest)} label:{Label("Share IPA"', updates)
        download = (ROOT / "App/UpdateIPADownload.swift").read_text()
        self.assertIn("info.isSymbolicLink != true", download)
        self.assertIn("DiskSaveIO.verifyDownloadedCopy(file,size:size,sha256:sha256)", download)
        self.assertIn("SHA256.hash(data:ipa)", download)
