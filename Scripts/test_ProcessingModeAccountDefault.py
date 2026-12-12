"""Source regression guards for the iOS account-default processing selection."""
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
MODEL = (ROOT / "App/GarlicTransferApp.swift").read_text()
VIEW = (ROOT / "App/WorkflowUtilities.swift").read_text()


class ProcessingModeAccountDefaultTests(unittest.TestCase):
    def test_matching_default_resets_before_manual_override(self):
        body = MODEL.split("    func setProcessingMode(", 1)[1].split("    func resetProcessingMode()", 1)[0]
        self.assertRegex(body, r"if\s+mode\s*==\s*accountDefaultProcessingMode\s*\{\s*resetProcessingMode\(\)\s*return\s*\}")
        self.assertLess(body.index("resetProcessingMode()"), body.index("manualProcessingMode=mode"))
        self.assertIn('UserDefaults.standard.set(mode.rawValue,forKey:"queueProcessingMode")', body)

    def test_reset_clears_published_override_and_saved_preference(self):
        body = MODEL.split("    func resetProcessingMode()", 1)[1].split("    private var submissionRetryDate", 1)[0]
        self.assertIn("guard !busy", body)
        self.assertIn("manualProcessingMode=nil", body)
        self.assertIn('UserDefaults.standard.removeObject(forKey:"queueProcessingMode")', body)
        self.assertIn('@Published private(set) var manualProcessingMode=QueueProcessingMode(rawValue:UserDefaults.standard.string(forKey:"queueProcessingMode") ?? "")', MODEL)
        self.assertIn("var accountDefaultProcessingMode:QueueProcessingMode { .accountDefault(priority:hasVerifiedPriority) }", MODEL)

    def test_existing_permissions_and_local_mode_are_preserved(self):
        body = MODEL.split("    func setProcessingMode(", 1)[1].split("    func resetProcessingMode()", 1)[0]
        self.assertLess(body.index("guard !busy,!useLocalWorker,mode == .standard || !fastProcessingLocked"), body.index("if mode == accountDefaultProcessingMode"))
        self.assertIn("if useLocalWorker {return .standard}", MODEL)
        self.assertIn("QueueProcessingMode.allowsFast(priority:hasVerifiedPriority,developerOverride:UpdateMonitor.shared.canOverrideFast)", MODEL)

    def test_picker_and_green_indicator_follow_published_override(self):
        body = VIEW.split('Section("Processing speed")', 1)[1].split('Section("Cache")', 1)[0]
        self.assertIn("model.setProcessingMode($0)", body)
        self.assertIn("if model.manualProcessingMode != nil", body)
        self.assertIn('Button("Use account default"){model.resetProcessingMode()}', body)
        self.assertRegex(body, r'else\s*\{\s*Label\("Using account default",systemImage:"checkmark.circle"\)\s*\.garlicFont\(\.caption\)\.foregroundStyle\(\.green\)')
