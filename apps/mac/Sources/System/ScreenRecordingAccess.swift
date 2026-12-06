import AppKit
import CoreGraphics

protocol ScreenRecordingAccess: Sendable {
    var isGranted: Bool { get }
    /// Asks macOS for the grant. Returns the grant at once.
    func request() -> Bool
    func openSettings()
}

/// Screen Recording of the app. Ad-hoc signed dev builds lose the grant on each build.
struct SystemScreenRecordingAccess: ScreenRecordingAccess {
    var isGranted: Bool { CGPreflightScreenCaptureAccess() }

    func request() -> Bool { CGRequestScreenCaptureAccess() }

    /// Opens System Settings › Privacy & Security › Screen Recording.
    func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }
}
