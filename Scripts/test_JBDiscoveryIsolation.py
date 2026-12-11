"""Source-level guard for independent JB setup and automatic PS5 discovery."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODEL = (ROOT / "App/GarlicTransferApp.swift").read_text()
VIEW = (ROOT / "App/LocalJBWorkerSettingsView.swift").read_text()

class JBDiscoveryIsolationTests(unittest.TestCase):
    def test_entry_cancels_only_automatic_discovery(self):
        body = MODEL.split("func beginJBConfiguration(", 1)[1].split("func endJBConfiguration(", 1)[0]
        self.assertIn("if searching && automaticDiscovery", body)
        self.assertLess(body.index("probeGeneration=UUID()"), body.index("discoveryTask?.cancel()"))
        self.assertIn("searching=false", body)
        for mutation in ("selectedConsole=nil", "items=", "removeObject", "autoReconnect=", "pairing=false"):
            self.assertNotIn(mutation, body)

    def test_automatic_entry_points_are_gated(self):
        self.assertIn("guard jbConfigurationScopes.isEmpty,pairedProbeTask==nil", MODEL)
        self.assertIn("if self.jbConfigurationScopes.isEmpty && !self.uploadReviewActive", MODEL)
        self.assertIn("guard !automatic || jbConfigurationScopes.isEmpty", MODEL)
        self.assertIn("guard canManageConsoles else", MODEL.split("func discover(manual:", 1)[1])

    def test_view_lifetime_releases_scope_and_protects_active_work(self):
        self.assertIn("model.beginJBConfiguration(discoveryScope)", VIEW)
        self.assertIn(".onDisappear{model.endJBConfiguration(discoveryScope)}", VIEW)
        self.assertIn("jbConfigurationScopes.remove(scope) != nil,jbConfigurationScopes.isEmpty", MODEL)
        self.assertIn("var canInspectLocalWorker:Bool {!busy && !searching && !pairing}", MODEL)
        self.assertIn("guard !blocked else", VIEW.split("private func direct()", 1)[1])
