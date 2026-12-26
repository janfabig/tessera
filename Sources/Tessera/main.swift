import AppKit
import ServiceManagement
import TesseraCore

// Private but long-stable (window switchers rely on it): the window-server number of an Accessibility window.
@_silgen_name("_AXUIElementGetWindow")
func _AXUIElementGetWindow(_ element: AXUIElement, _ id: UnsafeMutablePointer<CGWindowID>) -> AXError

typealias Window = (element: AXUIElement, frame: CGRect, number: CGWindowID)

var observers: [pid_t: AXObserver] = [:]
var lastFocused: AXUIElement?
var layouts = Layouts<CGWindowID>()
var observation: Timer?
var loggedLayouts: [Set<CGWindowID>] = []
var paused = false
var recent = RecentWindows<CGWindowID>()

func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func frameOf(_ window: AXUIElement) -> CGRect? {
    guard let position = attribute(window, kAXPositionAttribute),
          let size = attribute(window, kAXSizeAttribute) else { return nil }
    var frame = CGRect.zero
    AXValueGetValue(position as! AXValue, .cgPoint, &frame.origin)
    AXValueGetValue(size as! AXValue, .cgSize, &frame.size)
    return frame
}

/// An app's focused window, asking with a short timeout and skipping apps that recently did not answer.
func focusedWindow(of pid: pid_t) -> AXUIElement? {
    guard !busyApps.isBusy(pid) else { return nil }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    var value: CFTypeRef?
    let result = AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value)
    // Only a timeout counts: like the window list, this answer says nothing about the window's own.
    guard result == .success, let value else {
        busyApps.record(pid, result)
        return nil
    }
    let window = value as! AXUIElement
    AXUIElementSetMessagingTimeout(window, 0.25)
    return window
}

func owner(of element: AXUIElement) -> pid_t {
    var pid: pid_t = 0
    AXUIElementGetPid(element, &pid)
    return pid
}

func runningApp(_ note: Notification) -> NSRunningApplication? {
    note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
}

func log(_ message: String) {
    FileHandle.standardError.write(Data("\(Date().formatted(date: .omitted, time: .standard)) \(message)\n".utf8))
}

func describe(_ window: Window) -> String {
    let app = NSRunningApplication(processIdentifier: owner(of: window.element))?.localizedName ?? "?"
    let f = window.frame
    return "#\(window.number) \(app) (\(Int(f.minX)),\(Int(f.minY)) \(Int(f.width))x\(Int(f.height)))"
}

func displayBounds() -> [CGRect] {
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &count)
    return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
}

/// On-screen windows of all visible regular apps, backmost first. Windows the window server does not
/// list as on screen, such as those on another Space, are left out so they are never raised. Being on
/// screen is what counts: an app restored from the Dock still reports its window as minimized for a moment.
func allWindows() -> [Window] {
    let onScreen = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
        as? [[String: Any]] ?? []
    // Normal-level windows only: a raise cannot lift a tile above an always-on-top window.
    let normal = onScreen.filter { $0[kCGWindowLayer as String] as? Int == 0 }
    let depth = Dictionary(normal.enumerated().compactMap { index, info in
        (info[kCGWindowNumber as String] as? CGWindowID).map { ($0, index) }
    }) { first, _ in first }
    // The window server's own bounds stand in when an app does not answer for a frame in time: a window
    // left out of a look would count as gone.
    let bounds = Dictionary(normal.compactMap { info -> (CGWindowID, CGRect)? in
        guard let number = info[kCGWindowNumber as String] as? CGWindowID,
              let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: dictionary) else { return nil }
        return (number, rect)
    }) { first, _ in first }
    return NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular && !$0.isHidden }
        .flatMap { app -> [(window: Window, depth: Int)] in
            guard let windows = axWindows(of: app.processIdentifier) else { return [] }
            // Takes no app off the busy list: it asks fewer questions than the switcher, so an answer to all
            // of them says nothing about the ones the switcher waits for.
            return windows.compactMap { window -> (window: Window, depth: Int)? in
                var number: CGWindowID = 0
                guard _AXUIElementGetWindow(window, &number) == .success, let rank = depth[number],
                      !busyApps.isBusy(app.processIdentifier),
                      (windowAttribute(window, kAXRoleAttribute, of: app.processIdentifier) as? String)
                          .map({ $0 == kAXWindowRole as String }) ?? true,
                      let frame = frameOf(window) ?? bounds[number] else { return nil }
                return ((window, frame, number), rank)
            }
        }
        .sorted { $0.depth > $1.depth }
        .map(\.window)
}

/// The login session window numbers belong to: they start over after a reboot or a new login, so saved
/// layouts from another session would pair unrelated windows.
func sessionMarker() -> String {
    var boot = timeval()
    var size = MemoryLayout<timeval>.size
    sysctlbyname("kern.boottime", &boot, &size, nil, 0)
    let session = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionUniqueSessionUUID"]
    return "\(boot.tv_sec) \(session.map { String(describing: $0) } ?? "")"
}

let layoutsKey = "layouts"

func saveLayouts() {
    guard let data = try? JSONEncoder().encode(layouts), let displays = try? JSONEncoder().encode(displayBounds()) else {
        // An older save must not come back after a restart as if it were current.
        UserDefaults.standard.removeObject(forKey: layoutsKey)
        log("could not save the arranged layouts")
        return
    }
    UserDefaults.standard.set(["session": sessionMarker(), "displays": displays, "layouts": data], forKey: layoutsKey)
}

/// What was arranged before Tessera restarted, for example for an update, in the same login session.
/// After a display change Tessera starts fresh: what moved meanwhile cannot be told from what the
/// system moved, and the first look learns the tiles in view as they are now.
func restoreLayouts() {
    guard let saved = UserDefaults.standard.dictionary(forKey: layoutsKey), saved["session"] as? String == sessionMarker(),
          let displays = saved["displays"] as? Data, (try? JSONDecoder().decode([CGRect].self, from: displays)) == displayBounds(),
          let data = saved["layouts"] as? Data,
          let restored = try? JSONDecoder().decode(Layouts<CGWindowID>.self, from: data) else { return }
    layouts = restored
    log("restored arranged together: \(layouts.standing.map { $0.sorted() })")
}

/// Looks at which windows were moved once the screen has settled: snapping animates, and the window
/// server reorders a moment after a switch.
func observeSoon() {
    observation?.invalidate()
    observation = Timer.scheduledTimer(withTimeInterval: 0.4, repeats: false) { _ in
        layouts.observe(allWindows().map { ($0.number, $0.frame) }, displays: displayBounds())
        saveLayouts()
        publishSwitcherSnapshot()
        if layouts.standing != loggedLayouts {
            loggedLayouts = layouts.standing
            log("arranged together: \(layouts.standing.map { $0.sorted() })")
        }
    }
}

/// Watches one app for switches between its own windows and for windows being moved or resized.
func attach(_ pid: pid_t) {
    guard observers[pid] == nil else { return }
    var observer: AXObserver?
    let callback: AXObserverCallback = { _, element, notification, _ in
        let restored = notification as String == kAXWindowDeminiaturizedNotification
        guard notification as String == kAXFocusedWindowChangedNotification || restored else {
            observeSoon()  // a window was moved or resized, for example snapped into a layout
            return
        }
        let pid = owner(of: element)
        // Raising a background window makes its app report a focus change; following it would loop.
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        // A window back from the Dock in the app already in front comes with no activation, and may be
        // the window handled last; it is still a switch to it.
        if restored { lastFocused = nil }
        noteFocus(in: pid)
        focusMoved(in: pid)
    }
    let app = AXUIElementCreateApplication(pid)
    guard AXObserverCreate(pid, callback, &observer) == .success, let observer,
          AXObserverAddNotification(observer, app, kAXFocusedWindowChangedNotification as CFString, nil) == .success
    else { return }  // retried on the app's next activation
    for change in [kAXWindowMovedNotification, kAXWindowResizedNotification, kAXWindowDeminiaturizedNotification] {
        AXObserverAddNotification(observer, app, change as CFString, nil)
    }
    CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    observers[pid] = observer
}

/// Records the app's focused window as the one used last, for the switcher's order.
func noteFocus(in pid: pid_t) {
    guard let focused = focusedWindow(of: pid) else { return }
    var number: CGWindowID = 0
    if _AXUIElementGetWindow(focused, &number) == .success, number != 0 { noteUse(number) }
}

func noteUse(_ window: CGWindowID) {
    WindowSwitcher.shared.noteFocus(on: window)
    recent.focus(window)
    publishSwitcherSnapshot()
}

/// A window picked alone from an opened group in the switcher: for this switch its group stays where it is.
var aloneUntil: (window: CGWindowID, until: Date)?

func pickedAlone(_ window: CGWindowID) {
    // Long enough for the activation and the app's focus report, both of which reach focusMoved.
    aloneUntil = (window, Date().addingTimeInterval(1.5))
}

/// Hands the order of use and the remembered layouts to the switcher's key thread.
func publishSwitcherSnapshot() {
    WindowSwitcher.shared.publish(recent: recent, groups: paused ? [] : layouts.standing)
}

/// Raises the hidden members of the group of an app's focused window. Runs when the app is activated
/// or reports a focus change between its own windows. The group is the layout the window was last
/// arranged in, checked against the current frames.
func focusMoved(in pid: pid_t) {
    guard !paused else { return }  // windows moved meanwhile are still remembered: observing goes on
    // Ask the app rather than trust the notification: after our own raises its window is stale.
    guard let focused = focusedWindow(of: pid) else { return }
    // Our raises can echo back as focus reports for the window just handled; following them would loop.
    if let lastFocused, CFEqual(lastFocused, focused) { return }
    lastFocused = focused
    let started = Date()

    // A snap just before this switch is looked at now, before the switch covers it.
    if observation?.isValid == true { observation?.fire() }
    let windows = allWindows()
    guard let picked = windows.first(where: { CFEqual($0.element, focused) }) else { return }
    if let alone = aloneUntil, alone.window == picked.number, Date() < alone.until {
        observeSoon()
        return
    }
    let partners = layouts.partners(of: picked.number, onScreen: Set(windows.map(\.number)))
    let raised = windowsToRaise(
        picked: picked.number, windows: windows.map { ($0.number, $0.frame) }, displays: displayBounds(), partners: partners
    ).compactMap { number in windows.first { $0.number == number } }
    log("picked \(describe(picked)), remembered partners \(partners.sorted()), raising \(raised.map(describe)) after \(Int(Date().timeIntervalSince(started) * 1000)) ms, back to front: \(windows.map(describe))")
    observeSoon()  // a new window has no move to announce it

    let others = raised.map(\.element)
    for other in others {
        AXUIElementPerformAction(other, kAXRaiseAction as CFString)
    }
    // Put the picked window back on top, unless the user has moved on within this app: an oversized
    // member can overlap it, and a member of the same app may take focus. This runs on every switch,
    // so a switch handled late, after the user has already switched on, is covered again by the next.
    guard let now = focusedWindow(of: pid),
          CFEqual(now, focused) || others.contains(where: { CFEqual($0, now) }) else { return }
    AXUIElementPerformAction(focused, kAXRaiseAction as CFString)
    AXUIElementSetAttributeValue(focused, kAXMainAttribute as CFString, kCFBooleanTrue)
}

func start() {
    // A hung app must not stall every switch: the default wait per Accessibility call is several seconds.
    AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 1.0)

    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        attach(app.processIdentifier)
    }
    restoreLayouts()
    observeSoon()
    let center = NSWorkspace.shared.notificationCenter
    // Switching between apps (AltTab, Dock, Cmd-Tab) reports only an activation, never a focus change.
    center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
        lastFocused = nil  // an activation is never an echo of our own raises
        guard let app = runningApp(note), app.activationPolicy == .regular else { return }
        attach(app.processIdentifier)  // covers apps launched after Tessera
        noteFocus(in: app.processIdentifier)
        focusMoved(in: app.processIdentifier)
    }
    center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
        guard let app = runningApp(note) else { return }
        WindowSwitcher.shared.appTerminated(app.processIdentifier)  // quit from the switcher, or any other way
        guard let observer = observers.removeValue(forKey: app.processIdentifier) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }
    if UserDefaults.standard.bool(forKey: WindowSwitcher.enabledKey) { WindowSwitcher.shared.enable() }
}

/// Three by three mosaic stones with one lit, as in the app icon. A template image, so macOS tints it.
func mosaicGlyph() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
        let stone: CGFloat = 4.4, step: CGFloat = 6, inset: CGFloat = 0.8
        for row in 0..<3 {
            for column in 0..<3 {
                let lit = row == litStone.row && column == litStone.column
                NSColor.black.withAlphaComponent(lit ? 1 : 0.4).setFill()
                let frame = NSRect(x: inset + CGFloat(column) * step, y: inset + CGFloat(row) * step, width: stone, height: stone)
                NSBezierPath(roundedRect: frame, xRadius: 1.1, yRadius: 1.1).fill()
            }
        }
        return true
    }
    image.isTemplate = true
    return image
}
let litStone = (row: 0, column: 2)

/// The menu bar icon: window switcher, pause grouping, start at login, hide the icon, quit.
final class Menu: NSObject, NSMenuDelegate, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    let switcher = NSMenuItem(title: "Window Switcher", action: #selector(toggleSwitcher), keyEquivalent: "")
    let pause = NSMenuItem(title: "Pause Grouping", action: #selector(togglePause), keyEquivalent: "")
    let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")

    override init() {
        super.init()
        item.button?.image = mosaicGlyph()
        item.button?.toolTip = "Tessera"
        let menu = NSMenu()
        menu.delegate = self
        for entry in [switcher, pause, login] {
            entry.target = self
            menu.addItem(entry)
        }
        menu.addItem(.separator())
        let hide = NSMenuItem(title: "Hide Menu Bar Icon", action: #selector(hideIcon), keyEquivalent: "")
        hide.target = self
        menu.addItem(hide)
        item.isVisible = !UserDefaults.standard.bool(forKey: hiddenKey)
        let quit = NSMenuItem(title: "Quit Tessera", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        item.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        switcher.state = WindowSwitcher.shared.enabled ? .on : .off
        pause.state = paused ? .on : .off
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    /// Off hands ⌘⇥ back to AltTab or macOS at once. The choice is kept for the next start.
    @objc func toggleSwitcher() {
        let switcher = WindowSwitcher.shared
        if switcher.enabled { switcher.disable() } else if !switcher.enable() { return }  // no Accessibility yet
        UserDefaults.standard.set(switcher.enabled, forKey: WindowSwitcher.enabledKey)
    }

    @objc func togglePause() {
        paused.toggle()
        item.button?.appearsDisabled = paused
        publishSwitcherSnapshot()
    }

    func applicationWillTerminate(_ notification: Notification) {
        giveBackNativeSwitcher()
    }

    @objc func hideIcon() {
        item.isVisible = false
        UserDefaults.standard.set(true, forKey: hiddenKey)
    }

    /// Opening Tessera.app while it runs brings the hidden icon back: the only way left to reach the menu.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        item.isVisible = true
        UserDefaults.standard.set(false, forKey: hiddenKey)
        return false
    }

    @objc func toggleLogin() {
        let service = SMAppService.mainApp
        do {
            if service.status == .enabled { try service.unregister() } else { try service.register() }
        } catch {
            // macOS may refuse or want approval first; its Login Items page lets the user decide.
            SMAppService.openSystemSettingsLoginItems()
        }
    }
}

// Start at login, once: after that the choice in the menu or in System Settings stands. Only an
// installed copy is added, never one opened from Downloads or the build folder.
let loginKey = "addedToLoginItems"
if Bundle.main.bundlePath.contains("/Applications/"),
   !UserDefaults.standard.bool(forKey: loginKey), (try? SMAppService.mainApp.register()) != nil {
    UserDefaults.standard.set(true, forKey: loginKey)
}

let app = NSApplication.shared
let hiddenKey = "menuBarIconHidden"
let menu = Menu()
app.delegate = menu

// Quitting from Activity Monitor or with pkill skips applicationWillTerminate; macOS's own ⌘⇥ must
// still come back, or it does nothing until Tessera runs again.
// Handled off the main thread: a main thread waiting on a hung app must not hold up giving ⌘⇥ back.
let signalQueue = DispatchQueue(label: "Tessera.signals")
let quitSignals = [SIGTERM, SIGINT, SIGHUP].map { number in
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: signalQueue)
    source.setEventHandler {
        giveBackNativeSwitcher()
        exit(0)
    }
    source.resume()
    return source
}

// Tessera may have stopped without giving ⌘⇥ back (a forced quit, a crash). Every start gives it back
// first; turning the switcher on takes it over again. This also sets up the saved state before the crash
// handlers below could be the first to read it.
giveBackNativeSwitcher()

// A crash would leave ⌘⇥ off for the whole login session. Best effort: give it back, then crash as
// before. A forced quit (kill -9) cannot be caught; the next start gives it back instead, above.
for number in [SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGABRT] {
    signal(number) { number in
        giveBackNativeSwitcherAfterCrash()
        signal(number, SIG_DFL)
        raise(number)
    }
}

// macOS shows its own Accessibility prompt; Tessera starts as soon as access is granted, no restart needed.
if AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) {
    start()
} else {
    Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { timer in
        guard AXIsProcessTrusted() else { return }
        timer.invalidate()
        start()
    }
}
app.run()
