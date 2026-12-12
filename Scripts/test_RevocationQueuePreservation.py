"""Source regression guard for the iOS-only revocation checkpoint boundary."""
import unittest
from pathlib import Path

SOURCE = (Path(__file__).resolve().parents[1] / "App" / "GarlicTransferApp.swift").read_text()

class RevocationQueuePreservationTests(unittest.TestCase):
    def test_revocation_checkpoint_does_not_rewrite_jobs(self):
        body = SOURCE.split("private func checkpointRevokedJobsIfIdle()->Bool {", 1)[1].split("    var savedRevokedInputs:", 1)[0]
        self.assertIn("try flushAcceptedJobCheckpoint()", body)
        for mutation in ("items=", "items.remove", ".job=nil", ".phase=", ".remoteBatchID=nil", ".remoteEncryptImage=nil", "acceptanceNeedsCheckpoint=false"):
            self.assertNotIn(mutation, body)
        self.assertIn("!accountStatusRejected && garlicSavesAccount != nil", body)

    def test_rejection_survives_restart_and_approval_is_not_blocked(self):
        self.assertIn('var accountStatusRejected=UserDefaults.standard.bool(forKey:"garlicRevocationCleanupPending")', SOURCE)
        body = SOURCE.split("    func authorize() {", 1)[1].split("    func reportImportEvent", 1)[0]
        self.assertIn("guard checkpointRevokedJobsIfIdle()", body)
        self.assertNotIn("guard !revocationCleanupPending", body)
        self.assertLess(body.index("try persist()"), body.index("try Keychain.save(replacement"))
        self.assertLess(body.index("try Keychain.save(replacement"), body.index('removeObject(forKey:"garlicRevocationCleanupPending")'))
