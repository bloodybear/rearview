import Foundation
import AppKit

enum SelfTest {
    @MainActor
    static func run() async {
        // Build verification must not request OS permissions or present interactive UI.
        _ = NSApplication.shared
        let settingsController = SettingsWindowController()
        requireNoViolations(
            overlayControlBarContractViolationsForSelfTest(),
            message: "overlay control bar contract failed"
        )
        requireNoViolations(
            mirrorControlBarContractViolationsForSelfTest(),
            message: "mirror control bar contract failed"
        )
        requireNoViolations(
            selectionPanelContractViolationsForSelfTest(),
            message: "selection panel interaction contract failed"
        )
        requireNoViolations(
            mirrorPlacementProbeContractViolationsForSelfTest(),
            message: "mirror placement probe contract failed"
        )
        requireNoViolations(
            settingsController.layoutContractViolationsForSelfTest(),
            message: "settings layout contract failed"
        )
        print("Self-test passed")
    }

    private static func requireNoViolations(_ violations: [String], message: String) {
        guard violations.isEmpty else {
            fputs(violations.joined(separator: "\n") + "\n", stderr)
            preconditionFailure(message)
        }
    }
}
