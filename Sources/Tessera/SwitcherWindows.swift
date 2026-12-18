import AppKit
import TesseraCore

/// Apps that recently let an Accessibility call time out, shared by the switcher's list and the
/// grouping's looks: one hung app costs one timeout, not one per look. Any thread.
final class BusyAppList {
    private let lock = NSLock()
    private var apps = BusyApps<pid_t>()

    func isBusy(_ pid: pid_t) -> Bool {
        lock.withLock { apps.isBusy(pid, at: ProcessInfo.processInfo.systemUptime) }
    }

    /// Records how an app answered; a timeout puts it on the list, an answer takes it off.
    func record(_ pid: pid_t, _ result: AXError) {
        lock.withLock {
            if result == .cannotComplete {
                let running = NSRunningApplication(processIdentifier: pid)?.launchDate.map { -$0.timeIntervalSinceNow }
                apps.markBusy(pid, at: ProcessInfo.processInfo.systemUptime, runningFor: running)
            }
            if result == .success { apps.markResponsive(pid) }
        }
    }
}
let busyApps = BusyAppList()

/// One attribute of an app's window, recording a timeout: an app that stops answering halfway is skipped
/// for its remaining windows rather than costing one timeout each.
func windowAttribute(_ window: AXUIElement, _ name: String, of pid: pid_t) -> CFTypeRef? {
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(window, name as CFString, &value)
    if result == .cannotComplete { busyApps.record(pid, result) }
    return result == .success ? value : nil
}

/// An app's windows, asking with a short timeout and skipping apps that recently did not answer.
func axWindows(of pid: pid_t) -> [AXUIElement] {
    guard !busyApps.isBusy(pid) else { return [] }
    let element = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(element, 0.25)  // the default wait is the global second
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &value)
    busyApps.record(pid, result)
    let windows = value as? [AXUIElement] ?? []
    windows.forEach { AXUIElementSetMessagingTimeout($0, 0.25) }  // windows do not inherit their app's timeout
    return windows
}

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
/// minimized, and their apps are not hidden. `apps` limits the list to these apps' windows.
func switchableWindows(of apps: Set<pid_t>? = nil) -> [SwitchableWindow] {
    let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    let frontToBack = onScreen.filter { $0[kCGWindowLayer as String] as? Int == 0 }
        .compactMap { $0[kCGWindowNumber as String] as? CGWindowID }
    let depth = Dictionary(frontToBack.enumerated().map { ($0.element, $0.offset) }) { first, _ in first }
    // An app reports a native tab in the background as a window of its own, which the window server
    // does not list; only windows it knows are real ones, so a hidden tabbed app is not listed per tab.
    let known = Set((CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? [])
        .compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
    let windows = NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && apps?.contains($0.processIdentifier) ?? true }
        .flatMap { app in standardWindows(of: app, onScreen: depth, known: known) }
    return windows.filter { $0.visible }.sorted { (depth[$0.number] ?? .max) < (depth[$1.number] ?? .max) } + windows.filter { !$0.visible }
}

private func standardWindows(of app: NSRunningApplication, onScreen depth: [CGWindowID: Int], known: Set<CGWindowID>) -> [SwitchableWindow] {
    let windows = axWindows(of: app.processIdentifier)
    // Read once: this runs off the main thread, where AppKit may change it between two reads.
    let hidden = app.isHidden
    return windows.compactMap { window in
        guard !busyApps.isBusy(app.processIdentifier) else { return nil }
        let subrole = windowAttribute(window, kAXSubroleAttribute, of: app.processIdentifier) as? String
        guard attribute(window, kAXRoleAttribute) as? String == kAXWindowRole as String,
              subrole == kAXStandardWindowSubrole as String || subrole == kAXDialogSubrole as String,
              let frame = frameOf(window) else { return nil }
        var number: CGWindowID = 0
        guard _AXUIElementGetWindow(window, &number) == .success, number != 0 else { return nil }
        // On screen wins: right after a restore from the Dock an app still reports the window as minimized
        // for about half a second.
        let minimized = depth[number] == nil && attribute(window, kAXMinimizedAttribute) as? Bool == true
        guard depth[number] != nil || ((minimized || hidden) && known.contains(number)) else { return nil }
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
        let appElement = AXUIElementCreateApplication(window.pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        let frontmost = AXUIElementSetAttributeValue(appElement, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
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
