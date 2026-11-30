import AppKit

/// A window the switcher can show and focus.
struct SwitchableWindow {
    let number: CGWindowID
    let element: AXUIElement
    let pid: pid_t
    let frame: CGRect
    let title: String
    let minimized: Bool
    let appHidden: Bool
    /// On screen and not minimized: the window can be pictured and be part of a layout.
    var visible: Bool { !minimized && !appHidden }
}

/// Windows of all regular apps on the current Space, front to back, followed by minimized windows and
/// windows of hidden apps. Windows on other Spaces are left out: they are neither on screen nor
/// minimized, and their apps are not hidden.
func switchableWindows() -> [SwitchableWindow] {
    let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    let frontToBack = onScreen.filter { $0[kCGWindowLayer as String] as? Int == 0 }
        .compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
    let depth = Dictionary(frontToBack.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
    let windows = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }
        .flatMap { app in standardWindows(of: app, onScreen: depth) }
    return windows.filter { $0.visible }.sorted { (depth[$0.number] ?? .max) < (depth[$1.number] ?? .max) } + windows.filter { !$0.visible }
}

private func standardWindows(of app: NSRunningApplication, onScreen depth: [CGWindowID: Int]) -> [SwitchableWindow] {
    let element = AXUIElementCreateApplication(app.processIdentifier)
    // The switcher waits for this list; a hung app must not hold it up for the global second.
    AXUIElementSetMessagingTimeout(element, 0.25)
    guard let windows = attribute(element, kAXWindowsAttribute) as? [AXUIElement] else { return [] }
    // Read once: this runs off the main thread, where AppKit may change it between two reads.
    let hidden = app.isHidden
    return windows.compactMap { window in
        AXUIElementSetMessagingTimeout(window, 0.25)  // windows do not inherit their app element's timeout
        let subrole = attribute(window, kAXSubroleAttribute) as? String
        guard attribute(window, kAXRoleAttribute) as? String == kAXWindowRole as String,
              subrole == kAXStandardWindowSubrole as String || subrole == kAXDialogSubrole as String,
              let frame = frameOf(window) else { return nil }
        var number: CGWindowID = 0
        guard _AXUIElementGetWindow(window, &number) == .success, number != 0 else { return nil }
        let minimized = attribute(window, kAXMinimizedAttribute) as? Bool == true
        guard depth[number] != nil || minimized || hidden else { return nil }
        let title = attribute(window, kAXTitleAttribute) as? String ?? ""
        return SwitchableWindow(number: number, element: window, pid: app.processIdentifier, frame: frame,
                                title: title, minimized: minimized, appHidden: hidden)
    }
}

/// Brings one window to the front and gives it focus: unhides its app, restores it if minimized,
/// raises it and makes its app frontmost. `partners`, a group's other windows, are raised after that,
/// so the app's other windows cannot cover them, and the window is put back on top last. Runs off the
/// main thread: an app can take up to its messaging timeout to answer.
func focus(_ window: SwitchableWindow, with partners: [SwitchableWindow] = []) {
    focusQueue.async {
        let app = NSRunningApplication(processIdentifier: window.pid)
        if window.appHidden { app?.unhide() }
        if window.minimized {
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        // Frontmost through Accessibility works for a background app like Tessera, where macOS may
        // refuse a plain activation request; the request stays as a fallback.
        let frontmost = AXUIElementSetAttributeValue(AXUIElementCreateApplication(window.pid),
                                                     kAXFrontmostAttribute as CFString, kCFBooleanTrue)
        if frontmost != .success { app?.activate() }
        guard !partners.isEmpty else { return }
        raise(partners, then: window)
        // When the app finishes coming forward, macOS brings its other windows along, which can cover a
        // partner again; once it is active the partners go back on top, without waiting for the
        // activation notice that Tessera's general raising follows.
        let deadline = Date().addingTimeInterval(0.5)
        while NSWorkspace.shared.frontmostApplication?.processIdentifier != window.pid && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        raise(partners, then: window)
    }
}

/// A raise lifts a window of an app in the background without making that app active.
private func raise(_ partners: [SwitchableWindow], then window: SwitchableWindow) {
    for partner in partners {
        AXUIElementPerformAction(partner.element, kAXRaiseAction as CFString)
    }
    AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
}
private let focusQueue = DispatchQueue(label: "Tessera.focus", qos: .userInteractive)
