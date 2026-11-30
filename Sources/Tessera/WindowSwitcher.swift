import AppKit
import Carbon.HIToolbox
import TesseraCore

// Private but long-stable (AltTab relies on it): turns one of macOS's own shortcuts on or off for the
// login session. 1 and 2 are ⌘⇥ and ⇧⌘⇥, macOS's app switcher.
@_silgen_name("CGSSetSymbolicHotKeyEnabled")
private func CGSSetSymbolicHotKeyEnabled(_ hotKey: Int32, _ isEnabled: Bool) -> CGError
private let nativeSwitcherHotKeys: [Int32] = [1, 2]

/// ⌘⇥ switches between all windows, ⌥ and the key above ⇥ between the front app's windows.
///
/// Keys are read with an event tap on a thread of its own: macOS holds every keystroke on the system
/// until the tap answers, so it must never wait for the main thread, which makes slow Accessibility
/// calls. The tap thread decides alone whether a key is swallowed; the panel and focusing run on main.
/// Everything both threads touch is guarded by `lock`.
final class WindowSwitcher {
    static let shared = WindowSwitcher()
    static let enabledKey = "windowSwitcher"

    // Main thread only.
    private var tap: CFMachPort?
    private lazy var panel: SwitcherPanel = {
        let panel = SwitcherPanel()
        panel.onClick = { [unowned self] index in react(perform(.click(index))) }
        return panel
    }()

    // Shared; guarded by `lock`.
    private let lock = NSLock()
    private var activeTap: CFMachPort?
    private var tapRunLoop: CFRunLoop?
    /// The window just picked, until its app has surely come forward: a quick second ⌘⇥ must count it
    /// as the window the user is in, though macOS still reports the old one for a moment.
    private var lastPick: (window: CGWindowID, at: TimeInterval)?
    private var keys = SwitcherKeys()
    /// Each entry's windows, last used first.
    private var entries: [[SwitchableWindow]] = []
    /// The windows of the group opened with Enter, shown one by one; nil in the full list.
    private var openGroup: [SwitchableWindow]?
    private var columns = 1
    private var display = CGMainDisplayID()
    private var sessionModifier: CGEventFlags = []
    private var session = 0
    /// Keys whose press was swallowed: their release is swallowed too, so no app sees half a keystroke.
    private var swallowed = Set<Int64>()
    /// The order of use and the remembered layouts, handed over by the main thread.
    private var recentSnapshot = RecentWindows<CGWindowID>()
    private var groupsSnapshot: [Set<CGWindowID>] = []
    private var sameAppKey = Int64(kVK_ISO_Section)
    /// The key that types "q" in the current layout.
    private var quitKey = Int64(kVK_ANSI_Q)
    /// Apps asked to quit that have not yet: their windows are drawn faded.
    private var quitting = Set<pid_t>()

    /// What the main thread does after a key: all it needs is captured under the lock.
    private enum Reaction {
        case start(session: Int, entries: [[SwitchableWindow]], selection: Int, columns: Int, display: CGDirectDisplayID)
        /// A level changed: into a group or back to the full list.
        case show(entries: [[SwitchableWindow]], selection: Int, columns: Int, display: CGDirectDisplayID)
        case select(Int)
        /// The entry's windows, the one to focus first.
        case pick([SwitchableWindow])
        /// One window of an opened group: it comes forward without its group.
        case pickAlone(SwitchableWindow)
        /// Ask these apps to quit, as their own ⌘Q would; an app with unsaved work may ask first.
        case quit(Set<pid_t>)
        case close
    }

    var enabled: Bool { tap != nil }

    /// Starts reading keys and switches macOS's own ⌘⇥ off. Fails without Accessibility.
    /// Asks for Screen Recording for the pictures. Main thread.
    @discardableResult
    func enable() -> Bool {
        guard tap == nil else { return true }
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged].reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                          eventsOfInterest: mask, callback: tapCallback, userInfo: nil),
              let source = CFMachPortCreateRunLoopSource(nil, tap, 0) else { return false }
        self.tap = tap
        lock.withLock { activeTap = tap }
        updateSameAppKey()
        keys = SwitcherKeys()
        let thread = Thread { [self] in
            lock.withLock { tapRunLoop = CFRunLoopGetCurrent() }
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
            CFRunLoopRun()  // until disable() stops it
        }
        thread.name = "Tessera keys"
        thread.qualityOfService = .userInteractive
        thread.start()
        // In password fields macOS hides keys from taps, and its own switcher would show instead.
        setNativeSwitcher(enabled: false)
        Thumbnails.requestAccess()
        Thumbnails.refresh(switchableWindows().filter(\.visible).map { ($0.number, $0.frame) },
                           maxPoints: SwitcherPanel.thumbnailBox) { _ in }
        return true
    }

    /// Stops reading keys and gives ⌘⇥ back to macOS. Main thread.
    func disable() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        self.tap = nil
        lock.withLock {
            activeTap = nil
            // Invalidating does not wake the thread's run loop; without a stop it would wait forever.
            if let tapRunLoop { CFRunLoopStop(tapRunLoop) }
            tapRunLoop = nil
            if keys.isActive { _ = keys.handle(.cancel, count: entries.count) }
            entries = []
            swallowed = []
            session += 1
        }
        panel.dismiss()
        setNativeSwitcher(enabled: true)
    }

    /// Gives ⌘⇥ back to macOS when Tessera quits; without it, ⌘⇥ would do nothing until Tessera runs again.
    func restoreNativeSwitcher() {
        if enabled { setNativeSwitcher(enabled: true) }
    }

    /// The main thread hands over what the tap thread needs to order and group entries.
    func publish(recent: RecentWindows<CGWindowID>, groups: [Set<CGWindowID>]) {
        lock.withLock {
            recentSnapshot = recent
            groupsSnapshot = groups
        }
    }

    // MARK: Tap thread

    /// Returns nil to swallow the event.
    fileprivate func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS turns a slow tap off; keys pressed meanwhile went by unseen, a release among them.
            if let tap = lock.withLock({ activeTap }) { CGEvent.tapEnable(tap: tap, enable: true) }
            releaseIfLetGo(CGEventSource.flagsState(.combinedSessionState))
            return pass
        case .flagsChanged:
            releaseIfLetGo(event.flags)
            return pass  // apps must see the modifier go up
        case .keyUp:
            let code = event.getIntegerValueField(.keyboardEventKeycode)
            return lock.withLock { swallowed.remove(code) != nil } ? nil : pass
        case .keyDown:
            return keyDown(event) ? nil : pass
        default:
            return pass
        }
    }

    /// Returns whether the key was swallowed.
    private func keyDown(_ event: CGEvent) -> Bool {
        releaseIfLetGo(event.flags)  // a release the tap missed while macOS had switched it off
        let code = event.getIntegerValueField(.keyboardEventKeycode)
        let (active, key, quit) = lock.withLock { (keys.isActive, sameAppKey, quitKey) }
        guard let input = input(code, event.flags, active: active, sameAppKey: key, quitKey: quit) else {
            // While the switcher is open no other key reaches the app underneath: ⌘Q must not quit it.
            // A ⇥ still held after letting go of ⌘ keeps repeating; those repeats must not type either.
            let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return lock.withLock {
                let swallow = keys.isActive || (repeating && swallowed.contains(code))
                if swallow { swallowed.insert(code) } else { swallowed.remove(code) }
                return swallow
            }
        }
        if case .trigger(let mode, _) = input, !active {
            let built = build(mode)  // Accessibility calls, outside the lock
            let reaction: Reaction? = lock.withLock {
                // Unticked while the list was being built: nothing could ever close a session now.
                guard activeTap != nil, !keys.isActive else { return nil }
                let outcome = keys.handle(input, count: built.entries.count, columns: built.columns, currentFirst: built.currentFirst)
                guard case .started(_, let selection) = outcome else { return nil }
                entries = built.entries
                openGroup = nil
                columns = built.columns
                display = built.display
                sessionModifier = mode == .all ? .maskCommand : .maskAlternate
                session += 1
                swallowed.insert(code)
                return .start(session: session, entries: entries, selection: selection, columns: columns, display: built.display)
            }
            // Nothing to show: the key goes on, so ⌥^ still types and ⌘⇥ is not lost silently.
            guard let reaction else {
                lock.withLock { _ = swallowed.remove(code) }  // its release must go on too
                return false
            }
            react(reaction)
            return true
        }
        react(perform(input))
        lock.withLock { _ = swallowed.insert(code) }
        return true
    }

    private func releaseIfLetGo(_ flags: CGEventFlags) {
        let letGo = lock.withLock { keys.isActive && !flags.contains(sessionModifier) }
        if letGo { react(perform(.release)) }
    }

    private func input(_ code: Int64, _ flags: CGEventFlags, active: Bool, sameAppKey: Int64, quitKey: Int64) -> SwitcherKeys.Input? {
        let backwards = flags.contains(.maskShift)
        guard active else {
            if code == kVK_Tab && flags.contains(.maskCommand) && !flags.contains(.maskControl) {
                return .trigger(.all, backwards: backwards)
            }
            if code == sameAppKey && flags.contains(.maskAlternate) && !flags.contains(.maskCommand) && !flags.contains(.maskControl) {
                return .trigger(.sameApp, backwards: backwards)
            }
            return nil
        }
        switch code {
        case Int64(kVK_Tab), sameAppKey: return .trigger(.all, backwards: backwards)  // steps whichever list is open
        case quitKey: return .quit
        case Int64(kVK_LeftArrow): return .move(.left)
        case Int64(kVK_RightArrow): return .move(.right)
        case Int64(kVK_UpArrow): return .move(.up)
        case Int64(kVK_DownArrow): return .move(.down)
        case Int64(kVK_Escape): return .cancel
        case Int64(kVK_Return), Int64(kVK_ANSI_KeypadEnter): return .expand(members: 0)  // the count is filled in under the lock
        default: return nil
        }
    }

    /// The entries for a new session, capped to what fits on the display with the mouse.
    private func build(_ mode: SwitcherKeys.Mode) -> (entries: [[SwitchableWindow]], columns: Int, currentFirst: Bool, display: CGDirectDisplayID) {
        let windows = switchableWindows()
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        // The window the user is in counts as used last, even if its focus was never reported.
        let pick = lock.withLock { lastPick.flatMap { ProcessInfo.processInfo.systemUptime - $0.at < 1 ? $0.window : nil } }
        let current = pick ?? front.flatMap(focusedWindowNumber)
        var (recent, groups) = lock.withLock { (recentSnapshot, groupsSnapshot) }
        if let current {
            recent.focus(current)
            lock.withLock { recentSnapshot.focus(current) }
            DispatchQueue.main.async { noteUse(current) }
        }
        let pool = mode == .sameApp ? windows.filter { $0.pid == front } : windows
        let byNumber = Dictionary(pool.map { ($0.number, $0) }) { first, _ in first }
        let visible = Set(pool.filter(\.visible).map(\.number))
        // Only remembered layouts collapse, and only in the list of all windows.
        groups = mode == .all ? groups.map { $0.intersection(visible) } : []
        let display = displayWithMouse()
        let bounds = CGDisplayBounds(display)
        // Leaves room for the menu bar and the Dock, which only AppKit knows on the main thread.
        let grid = switcherGrid(area: CGSize(width: bounds.width * 0.9, height: bounds.height * 0.8),
                                tile: SwitcherPanel.tileSize, padding: SwitcherPanel.padding, spacing: SwitcherPanel.spacing)
        let entries = switcherEntries(recent.ordered(pool.map(\.number)), layouts: groups)
            .prefix(grid.columns * grid.rows)
            .map { entry in entry.members.map { byNumber[$0]! } }
        let currentFirst = entries.first?.contains { $0.number == current } ?? false
        return (entries, grid.columns, currentFirst, display)
    }

    // MARK: Either thread

    /// Applies a key to the session and captures what the main thread must do.
    private func perform(_ input: SwitcherKeys.Input) -> Reaction? {
        lock.withLock {
            var input = input
            let selected = keys.selection
            if case .expand = input {
                // Enter opens only a group, and only from the full list.
                input = .expand(members: openGroup == nil && entries.indices.contains(selected) ? entries[selected].count : 1)
            }
            switch keys.handle(input, count: openGroup?.count ?? entries.count, columns: columns) {
            case .selected(let selection):
                return .select(selection)
            case .expanded(let selection):
                openGroup = entries[selected]
                return .show(entries: openGroup!.map { [$0] }, selection: selection, columns: columns, display: display)
            case .collapsed(let selection):
                openGroup = nil
                return .show(entries: entries, selection: selection, columns: columns, display: display)
            case .picked(let selection):
                let members = entries[selection]
                remember(pick: members[0])
                return .pick(members)
            case .pickedMember(let selection):
                let window = openGroup![selection]
                remember(pick: window)
                return .pickAlone(window)
            case .quit(let selection):
                // A group quits all its apps; inside an opened group, only the selected window's app.
                let windows = openGroup.map { [$0[selection]] } ?? entries[selection]
                return .quit(Set(windows.map(\.pid)))
            case .cancelled:
                entries = []
                openGroup = nil
                return .close
            case .started, .ignored:
                return nil
            }
        }
    }

    /// An app quit: while the switcher is open its windows leave the list, and the selection stays on
    /// the entry it was on, or the one after it. Main thread.
    func appTerminated(_ pid: pid_t) {
        let reaction: Reaction? = lock.withLock {
            quitting.remove(pid)
            guard keys.isActive, entries.contains(where: { $0.contains { $0.pid == pid } }) else { return nil }
            func without(_ list: [[SwitchableWindow]]) -> [[SwitchableWindow]] {
                list.map { $0.filter { $0.pid != pid } }.filter { !$0.isEmpty }
            }
            let shown = openGroup.map { $0.map { [$0] } } ?? entries
            keys.remove(shown.indices.filter { shown[$0].allSatisfy { $0.pid == pid } }, from: shown.count)
            entries = without(entries)
            openGroup = openGroup.map { $0.filter { $0.pid != pid } }
            let level = openGroup.map { $0.map { [$0] } } ?? entries
            guard !level.isEmpty else {
                _ = keys.handle(.cancel, count: 0)
                entries = []
                openGroup = nil
                return .close
            }
            return .show(entries: level, selection: keys.selection, columns: columns, display: display)
        }
        react(reaction)
    }

    /// Under the lock: a quick second ⌘⇥ must already see this pick.
    private func remember(pick window: SwitchableWindow) {
        recentSnapshot.focus(window.number)
        lastPick = (window.number, ProcessInfo.processInfo.systemUptime)
        entries = []
        openGroup = nil
    }

    private func react(_ reaction: Reaction?) {
        guard let reaction else { return }
        DispatchQueue.main.async { [self] in
            switch reaction {
            case .start(let session, let entries, let selection, let columns, let display):
                let quitting = lock.withLock { self.quitting }
                panel.arrange(entries.map { panelEntry($0, quitting: quitting) }, columns: columns, on: display)
                panel.select(selection)
                // A quick tap switches without the panel flashing up.
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in present(session, entries) }
                forgetClosedWindows()
            case .show(let entries, let selection, let columns, let display):
                let visible = panel.isVisible
                let quitting = lock.withLock { self.quitting }
                panel.arrange(entries.map { panelEntry($0, quitting: quitting) }, columns: columns, on: display)
                panel.select(selection)
                if visible { panel.present() }
            case .select(let selection):
                panel.select(selection)
            case .pickAlone(let window):
                panel.dismiss()
                noteUse(window.number)
                pickedAlone(window.number)
                focus(window)
            case .pick(let members):
                panel.dismiss()
                noteUse(members[0].number)
                // A group's other windows come forward at once, without waiting for the activation
                // that Tessera's general raising follows.
                focus(members[0], with: Array(members.dropFirst()))
            case .quit(let apps):
                // Many apps take a second or two to quit, and some ask about unsaved work first. Their
                // windows fade at once and leave the list once the app has quit (appTerminated); an app
                // still running after a few seconds is not quitting after all, and comes back to normal.
                apps.forEach { NSRunningApplication(processIdentifier: $0)?.terminate() }
                lock.withLock { quitting.formUnion(apps) }
                showCurrentLevel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
                    lock.withLock { quitting.subtract(apps) }
                    showCurrentLevel()
                }
            case .close:
                panel.dismiss()
            }
        }
    }

    // MARK: Main thread

    /// Redraws the list now shown, for example after its entries started or stopped quitting.
    private func showCurrentLevel() {
        react(lock.withLock {
            guard keys.isActive else { return nil }
            return .show(entries: openGroup.map { $0.map { [$0] } } ?? entries, selection: keys.selection, columns: columns, display: display)
        })
    }

    private func present(_ session: Int, _ entries: [[SwitchableWindow]]) {
        guard lock.withLock({ keys.isActive && self.session == session }) else { return }
        panel.present()
        let shown = entries.flatMap { $0 }.filter(\.visible).map { ($0.number, $0.frame) }
        Thumbnails.refresh(shown, maxPoints: SwitcherPanel.thumbnailBox) { [weak self] number in
            self?.panel.refresh(number)
        }
    }

    /// Drops the order and pictures of windows that no longer exist anywhere, on any Space.
    private func forgetClosedWindows() {
        let all = CGWindowListCopyWindowInfo(.optionAll, kCGNullWindowID) as? [[String: Any]] ?? []
        let existing = Set(all.compactMap { $0[kCGWindowNumber as String] as? CGWindowID })
        Thumbnails.keep(only: existing)
        recent.keep(only: existing)
        publishSwitcherSnapshot()
    }

    private func panelEntry(_ members: [SwitchableWindow], quitting: Set<pid_t>) -> PanelEntry {
        let apps = members.map { NSRunningApplication(processIdentifier: $0.pid) }
        let names = apps.map { $0?.localizedName ?? "?" }
        let title = members.count == 1 ? (members[0].title.isEmpty ? names[0] : members[0].title) : groupTitle(names)
        var seen = Set<pid_t>()
        let icons = zip(members, apps).compactMap { member, app in seen.insert(member.pid).inserted ? app?.icon : nil }
        return PanelEntry(title: title, icons: icons,
                          windows: zip(members, apps).map { ($0.number, $0.frame, $0.visible, $1?.icon) },
                          quitting: members.allSatisfy { quitting.contains($0.pid) })
    }

    private func setNativeSwitcher(enabled: Bool) {
        nativeSwitcherHotKeys.forEach { _ = CGSSetSymbolicHotKeyEnabled($0, enabled) }
    }

    /// The key above ⇥ in the current layout. macOS reports some ISO keyboards, such as the German
    /// MacBook one, as ANSI, so the layout decides: where the key next to the left ⇧ types "<", the
    /// key above ⇥ sends the ISO code (^ on German), otherwise the backtick key's code.
    private func updateSameAppKey() {
        let key = Int64(character(forKeyCode: kVK_ANSI_Grave) == "<" ? kVK_ISO_Section : kVK_ANSI_Grave)
        // Q is where the layout puts it: on a French keyboard, for example, where A is on a US one.
        let quit = Int64((0..<128).first { character(forKeyCode: $0) == "q" } ?? kVK_ANSI_Q)
        lock.withLock {
            sameAppKey = key
            quitKey = quit
        }
        if layoutObserver == nil {
            layoutObserver = DistributedNotificationCenter.default().addObserver(
                forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
            ) { [weak self] _ in self?.updateSameAppKey() }
        }
    }
    private var layoutObserver: NSObjectProtocol?
}

/// What a key types in the current layout without modifiers.
private func character(forKeyCode code: Int) -> String? {
    guard let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
          let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
    guard let bytes = CFDataGetBytePtr(data) else { return nil }
    let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
    var deadKeys: UInt32 = 0
    var chars = [UniChar](repeating: 0, count: 4)
    var length = 0
    guard UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                         OptionBits(kUCKeyTranslateNoDeadKeysBit), &deadKeys, chars.count, &length, &chars) == noErr else { return nil }
    return String(utf16CodeUnits: chars, count: length)
}

/// The number of an app's focused window. Waits at most a quarter second: ⌘⇥ is pressed most of all to
/// get away from an app that hangs, and every keystroke on the system waits for this answer.
private func focusedWindowNumber(of pid: pid_t) -> CGWindowID? {
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    guard let window = attribute(app, kAXFocusedWindowAttribute).map({ $0 as! AXUIElement }) else { return nil }
    AXUIElementSetMessagingTimeout(window, 0.25)
    var number: CGWindowID = 0
    return _AXUIElementGetWindow(window, &number) == .success && number != 0 ? number : nil
}

/// The display the mouse is on, in the window server's coordinates.
private func displayWithMouse() -> CGDirectDisplayID {
    let mouse = CGEvent(source: nil)?.location ?? .zero
    var display: CGDirectDisplayID = 0
    var count: UInt32 = 0
    return CGGetDisplaysWithPoint(mouse, 1, &display, &count) == .success && count > 0 ? display : CGMainDisplayID()
}

private let tapCallback: CGEventTapCallBack = { _, type, event, _ in
    WindowSwitcher.shared.handle(type, event)
}
