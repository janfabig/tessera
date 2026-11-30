import AppKit
import ScreenCaptureKit

/// The last picture of each window. The switcher shows these at once and refreshes the ones it shows,
/// so a press never waits for a capture.
enum Thumbnails {
    /// Main thread only.
    private(set) static var images: [CGWindowID: CGImage] = [:]

    /// Pictures need Screen Recording; without it the switcher shows app icons.
    static var allowed: Bool { CGPreflightScreenCaptureAccess() }

    /// Asks for Screen Recording once; macOS shows its own prompt or points to System Settings.
    static func requestAccess() {
        if !allowed { CGRequestScreenCaptureAccess() }
    }

    /// Captures the given windows in the background and calls `done` on the main thread for each new
    /// picture. Windows that cannot be captured, such as minimized ones, keep their last picture.
    static func refresh(_ windows: [(number: CGWindowID, frame: CGRect)], maxPoints: CGSize, done: @escaping (CGWindowID) -> Void) {
        guard allowed, !windows.isEmpty else { return }
        // The panel may show on any display; the sharpest one decides, so pictures are never blurry.
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: true) { content, _ in
            guard let content else { return }
            let byNumber = Dictionary(content.windows.map { ($0.windowID, $0) }) { first, _ in first }
            for window in windows {
                guard let shareable = byNumber[window.number], window.frame.width > 0, window.frame.height > 0 else { continue }
                let fit = min(1, maxPoints.width / window.frame.width, maxPoints.height / window.frame.height)
                let config = SCStreamConfiguration()
                config.width = max(1, Int(window.frame.width * fit * scale))
                config.height = max(1, Int(window.frame.height * fit * scale))
                config.showsCursor = false
                let filter = SCContentFilter(desktopIndependentWindow: shareable)
                SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { image, _ in
                    guard let image else { return }
                    DispatchQueue.main.async {
                        images[window.number] = image
                        done(window.number)
                    }
                }
            }
        }
    }

    /// Drops pictures of windows that are gone. Main thread only.
    static func keep(only present: Set<CGWindowID>) {
        images = images.filter { present.contains($0.key) }
    }
}
