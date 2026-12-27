import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import TesseraCore

@Suite("Remembering which windows were used last")
struct RecentWindowsTests {
    @Test("windows come most recently used first")
    func mostRecentFirst() {
        var recent = RecentWindows<String>()
        ["a", "b", "c"].forEach { recent.focus($0) }
        #expect(recent.ordered(["a", "b", "c"]) == ["c", "b", "a"])
    }

    @Test("windows never focused follow in the order given, front to back")
    func unknownWindowsKeepTheirOrder() {
        var recent = RecentWindows<String>()
        recent.focus("b")
        #expect(recent.ordered(["x", "b", "y"]) == ["b", "x", "y"])
    }

    @Test("windows that are gone are left out")
    func goneWindowsLeftOut() {
        var recent = RecentWindows<String>()
        ["a", "b"].forEach { recent.focus($0) }
        #expect(recent.ordered(["a"]) == ["a"])
    }

    @Test("focusing a window again moves it to the front")
    func refocusMovesToFront() {
        var recent = RecentWindows<String>()
        ["a", "b", "a"].forEach { recent.focus($0) }
        #expect(recent.ordered(["a", "b"]) == ["a", "b"])
    }
}

@Suite("Forgetting closed windows")
struct ForgettingWindowsTests {
    @Test("a window that is gone drops out of the order of use")
    func goneWindowForgotten() {
        var recent = RecentWindows<Int>()
        recent.focus(1)
        recent.focus(2)
        recent.keep(only: [1])
        #expect(recent.ordered([2, 1]) == [1, 2])
    }
}

@Suite("Giving macOS's shortcuts back")
struct NativeHotKeysTests {
    // Regression, from Rectangle's port: a shortcut that another switcher had off when Tessera took over
    // was turned off again on quit, though that switcher may have quit and turned it back on: ⌘⇥ was dead.
    @Test("only the shortcuts that were on are turned back on")
    func onlyThoseThatWereOn() {
        #expect(hotKeysToTurnBackOn([1, 2], before: [true, false]) == [1])
        #expect(hotKeysToTurnBackOn([1, 2], before: [false, false]) == [])
    }
}

@Suite("Reading a window's frame")
struct WindowFrameTests {
    @Test("a position and a size make a frame")
    func validFrame() throws {
        var origin = CGPoint(x: 10, y: 20)
        var size = CGSize(width: 300, height: 200)
        let position = try #require(AXValueCreate(.cgPoint, &origin))
        let extent = try #require(AXValueCreate(.cgSize, &size))
        #expect(windowFrame(position: position, size: extent) == CGRect(x: 10, y: 20, width: 300, height: 200))
    }

    // Regression, from Rectangle's port: a value of another kind was force-cast and crashed Tessera.
    @Test("an answer of another kind gives no frame")
    func wrongKind() throws {
        var size = CGSize(width: 300, height: 200)
        let extent = try #require(AXValueCreate(.cgSize, &size))
        #expect(windowFrame(position: "left" as CFString, size: extent) == nil)
        #expect(windowFrame(position: extent, size: extent) == nil)
    }
}

@Suite("Building the switcher's entries")
struct SwitcherEntriesTests {
    @Test("without layouts every window is its own entry, in the order given")
    func singleWindows() {
        #expect(switcherEntries(["a", "b", "c"], layouts: []).map(\.members) == [["a"], ["b"], ["c"]])
    }

    @Test("a layout is one entry where its most recently used member stands, led by that member")
    func layoutIsOneEntry() {
        let entries = switcherEntries(["a", "b", "c", "d"], layouts: [["d", "b"]])
        #expect(entries.map(\.members) == [["a"], ["b", "d"], ["c"]])
    }

    @Test("a layout with only one member in the list is no group")
    func lonelyMemberStaysSingle() {
        let entries = switcherEntries(["a", "b"], layouts: [["b", "gone"]])
        #expect(entries.map(\.members) == [["a"], ["b"]])
    }

    @Test("two layouts become two entries")
    func twoLayouts() {
        let entries = switcherEntries(["a", "b", "c", "d"], layouts: [["a", "c"], ["b", "d"]])
        #expect(entries.map(\.members) == [["a", "c"], ["b", "d"]])
    }

    @Test("three windows of a layout are one entry")
    func threeMembers() {
        let entries = switcherEntries(["x", "c", "a", "b"], layouts: [["a", "b", "c"]])
        #expect(entries.map(\.members) == [["x"], ["c", "a", "b"]])
    }
}

@Suite("Naming a group entry")
struct GroupTitleTests {
    @Test("app names are joined in member order")
    func joined() {
        #expect(groupTitle(["Code", "Brave"]) == "Code + Brave")
    }

    @Test("an app with several members is named once")
    func sameAppOnce() {
        #expect(groupTitle(["Ghostty", "Code", "Ghostty"]) == "Ghostty + Code")
    }
}

@Suite("Drawing a window inside an opened group")
struct MemberTileTests {
    // Regression, from Rectangle's port: inside an opened group each window filled its tile, so two
    // quarters looked larger than a half.
    @Test("a member's tile draws the whole group with the member on top")
    func wholeGroupMemberOnTop() {
        #expect(memberTile(["half", "top", "bottom"], showing: "top") == ["top", "half", "bottom"])
        #expect(memberTile(["half", "top"], showing: "half") == ["half", "top"])
    }
}

@Suite("Deciding when a window's picture is taken again")
struct ThumbnailDueTests {
    let now = Date(timeIntervalSinceReferenceDate: 1000)
    let half = CGSize(width: 960, height: 1055)

    @Test("a window without a picture is due")
    func noPicture() {
        #expect(thumbnailIsDue(captured: nil, size: half, now: now))
    }

    @Test("a recent picture at the same size is kept")
    func recentSameSize() {
        #expect(!thumbnailIsDue(captured: (now.addingTimeInterval(-1), half), size: half, now: now))
    }

    @Test("an old picture is due")
    func old() {
        #expect(thumbnailIsDue(captured: (now.addingTimeInterval(-4), half), size: half, now: now))
    }

    // Regression, from Rectangle's port: a window tiled again at another size kept its old picture,
    // stretched, for three seconds.
    @Test("a recent picture at another size is due")
    func recentOtherSize() {
        #expect(thumbnailIsDue(captured: (now.addingTimeInterval(-1), half), size: CGSize(width: 1280, height: 1055), now: now))
    }
}

@Suite("Fitting a layout into a thumbnail")
struct LayoutThumbnailTests {
    @Test("two halves keep their places and proportions")
    func twoHalves() {
        let fitted = fitLayout([("l", CGRect(x: 1470, y: 30, width: 960, height: 1050)),
                                ("r", CGRect(x: 2430, y: 30, width: 960, height: 1050))],
                               into: CGSize(width: 300, height: 120))
        let scale = 120.0 / 1050
        #expect(abs(fitted.size.height - 120) < 0.001)
        #expect(abs(fitted.size.width - 1920 * scale) < 0.001)
        #expect(fitted.places[0].id == "l" && fitted.places[0].rect.minX == 0)
        #expect(abs(fitted.places[1].rect.minX - 960 * scale) < 0.001)
    }

    @Test("a wide layout is limited by the width")
    func wideLayoutLimitedByWidth() {
        let fitted = fitLayout([("w", CGRect(x: 0, y: 0, width: 3440, height: 1410))], into: CGSize(width: 200, height: 120))
        #expect(abs(fitted.size.width - 200) < 0.001)
        #expect(abs(fitted.size.height - 1410 * 200 / 3440) < 0.001)
    }

    @Test("a window lower on screen is drawn lower in the thumbnail")
    func topDown() {
        let fitted = fitLayout([("top", CGRect(x: 0, y: 0, width: 100, height: 50)),
                                ("bottom", CGRect(x: 0, y: 50, width: 100, height: 50))],
                               into: CGSize(width: 100, height: 100))
        #expect(fitted.places[1].rect.minY == 50)
    }

    @Test("an empty or degenerate layout fits nothing")
    func degenerate() {
        #expect(fitLayout([(id: String, frame: CGRect)](), into: CGSize(width: 100, height: 100)).places.isEmpty)
        #expect(fitLayout([("z", CGRect(x: 0, y: 0, width: 0, height: 10))], into: CGSize(width: 100, height: 100)).places.isEmpty)
    }
}

@Suite("Fitting the switcher's grid on a screen")
struct SwitcherGridTests {
    @Test("as many tiles per row and rows as fit, with padding and spacing")
    func fits() {
        let grid = switcherGrid(area: CGSize(width: 1000, height: 400), tile: CGSize(width: 236, height: 168), padding: 8, spacing: 6)
        #expect(grid.columns == 4)  // 8 + 4 * 236 + 3 * 6 + 8 = 978
        #expect(grid.rows == 2)     // 8 + 2 * 168 + 6 + 8 = 358
    }

    @Test("always at least one tile")
    func atLeastOne() {
        let grid = switcherGrid(area: CGSize(width: 100, height: 50), tile: CGSize(width: 236, height: 168), padding: 8, spacing: 6)
        #expect(grid.columns == 1 && grid.rows == 1)
    }
}

@Suite("Handling the switcher's keys")
struct SwitcherKeysTests {
    @Test("the first press starts on the previous window, further presses step on and wrap")
    func stepping() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.trigger(.all, backwards: false), count: 3) == .started(.all, selection: 1))
        #expect(keys.handle(.trigger(.all, backwards: false), count: 3) == .selected(2))
        #expect(keys.handle(.trigger(.all, backwards: false), count: 3) == .selected(0))
        #expect(keys.handle(.trigger(.all, backwards: true), count: 3) == .selected(2))
    }

    @Test("starting backwards selects the last entry")
    func startBackwards() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.trigger(.all, backwards: true), count: 4) == .started(.all, selection: 3))
    }

    // Regression, from review: after clicking the desktop or closing an app's last window, the first entry
    // is the previous window, and preselecting the second skipped it.
    @Test("when the first entry is not the current window, the first press selects it")
    func firstIsNotCurrent() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.trigger(.all, backwards: false), count: 3, currentFirst: false) == .started(.all, selection: 0))
    }

    @Test("with one window the first press selects it")
    func oneWindow() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.trigger(.sameApp, backwards: false), count: 1) == .started(.sameApp, selection: 0))
    }

    @Test("with no windows nothing starts")
    func noWindows() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.trigger(.all, backwards: false), count: 0) == .ignored)
        #expect(keys.handle(.release, count: 0) == .ignored)
    }

    @Test("releasing the modifier picks the selection and ends the session")
    func releasePicks() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)
        #expect(keys.handle(.release, count: 3) == .picked(1))
        #expect(keys.handle(.release, count: 3) == .ignored)
    }

    @Test("escape cancels without picking")
    func escapeCancels() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)
        #expect(keys.handle(.cancel, count: 3) == .cancelled)
        #expect(keys.handle(.release, count: 3) == .ignored)
    }

    @Test("arrows move by one or by a row, clamped, and return picks")
    func arrowsAndReturn() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 7)
        #expect(keys.handle(.move(.right), count: 7, columns: 3) == .selected(2))
        #expect(keys.handle(.move(.down), count: 7, columns: 3) == .selected(5))
        #expect(keys.handle(.move(.down), count: 7, columns: 3) == .selected(5))
        #expect(keys.handle(.move(.left), count: 7, columns: 3) == .selected(4))
        #expect(keys.handle(.move(.up), count: 7, columns: 3) == .selected(1))
        #expect(keys.handle(.pick, count: 7) == .picked(1))
    }

    @Test("a click picks the clicked entry")
    func clickPicks() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)
        #expect(keys.handle(.click(2), count: 3) == .picked(2))
    }

    @Test("the other shortcut while a session runs steps that session instead of starting a second")
    func otherTriggerSteps() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)
        #expect(keys.handle(.trigger(.sameApp, backwards: false), count: 3) == .selected(2))
    }

    @Test("enter on a group opens its windows, starting on the member used last")
    func enterOpensGroup() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        #expect(keys.handle(.expand(members: 3), count: 4) == .expanded(selection: 0))
        #expect(keys.inGroup)
        #expect(keys.handle(.trigger(.all, backwards: false), count: 3) == .selected(1))
    }

    @Test("enter on a single window, or inside a group, does nothing")
    func enterOnSingle() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        #expect(keys.handle(.expand(members: 1), count: 4) == .ignored)
        #expect(!keys.inGroup)
        _ = keys.handle(.expand(members: 2), count: 4)
        #expect(keys.handle(.expand(members: 1), count: 2) == .ignored)
    }

    @Test("escape in a group goes back to the group in the full list, a second escape closes")
    func escapeGoesBack() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        _ = keys.handle(.move(.right), count: 4)
        _ = keys.handle(.expand(members: 2), count: 4)
        _ = keys.handle(.move(.right), count: 2)
        #expect(keys.handle(.cancel, count: 2) == .collapsed(selection: 2))
        #expect(!keys.inGroup && keys.isActive)
        #expect(keys.handle(.cancel, count: 4) == .cancelled)
    }

    @Test("letting go or clicking inside a group picks one of its windows")
    func pickMember() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        _ = keys.handle(.expand(members: 3), count: 4)
        _ = keys.handle(.trigger(.all, backwards: true), count: 3)
        #expect(keys.handle(.release, count: 3) == .pickedMember(2))
        #expect(!keys.isActive && !keys.inGroup)
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        _ = keys.handle(.expand(members: 3), count: 4)
        #expect(keys.handle(.click(1), count: 3) == .pickedMember(1))
    }

    @Test("Q asks to quit the selected entry's apps and keeps the switcher open")
    func quitKeepsSession() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.quit, count: 3) == .ignored)
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)
        #expect(keys.handle(.quit, count: 3) == .quit(1))
        #expect(keys.isActive)
    }

    @Test("when entries go away, the selection stays on the entry after the removed one")
    func reselectAfterRemoval() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 5)
        _ = keys.handle(.move(.right), count: 5)
        _ = keys.handle(.move(.right), count: 5)  // on entry 3
        // Entries 1 and 3 belonged to the quit app: entry 4 is now at index 2.
        keys.remove([1, 3], from: 5)
        #expect(keys.selection == 2)
        #expect(keys.handle(.release, count: 3) == .picked(2))
    }

    @Test("when the last entries go away, the selection moves to the new last one")
    func reselectAtEnd() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: true), count: 3)  // on entry 2
        keys.remove([2], from: 3)
        #expect(keys.selection == 1)
    }

    /// A window that appears while the switcher is open, such as a just launched app's first, joins in front.
    @Test("when entries join in front, the selection stays on its entry")
    func joinInFront() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)  // on entry 1
        keys.insertInFront(1, count: 4)
        #expect(keys.selection == 2)
        #expect(keys.handle(.release, count: 4) == .picked(2))
    }

    @Test("when entries join in front, an opened group comes back to its place")
    func joinInFrontInGroup() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 3)  // on entry 1
        _ = keys.handle(.expand(members: 2), count: 3)
        keys.insertInFront(2, count: 5)
        #expect(keys.handle(.cancel, count: 2) == .collapsed(selection: 3))
    }

    @Test("a new session starts in the full list")
    func newSessionNotInGroup() {
        var keys = SwitcherKeys()
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        _ = keys.handle(.expand(members: 2), count: 4)
        _ = keys.handle(.cancel, count: 2)
        _ = keys.handle(.cancel, count: 4)
        _ = keys.handle(.trigger(.all, backwards: false), count: 4)
        #expect(!keys.inGroup)
    }

    @Test("keys other than triggers do nothing without a session")
    func idleIgnoresKeys() {
        var keys = SwitcherKeys()
        #expect(keys.handle(.move(.right), count: 3) == .ignored)
        #expect(keys.handle(.cancel, count: 3) == .ignored)
        #expect(keys.handle(.click(0), count: 3) == .ignored)
        #expect(keys.isActive == false)
    }
}

@Suite("Keys held down")
struct KeyRepeatTests {
    // Regression, from AltTab's history: holding Q quit the next app once the first had quit.
    @Test("only stepping repeats while a key is held; quitting, going back and opening do not")
    func onlySteppingRepeats() {
        #expect(SwitcherKeys.Input.trigger(.all, backwards: false).repeatsWhenHeld)
        #expect(SwitcherKeys.Input.move(.right).repeatsWhenHeld)
        #expect(!SwitcherKeys.Input.quit.repeatsWhenHeld)
        #expect(!SwitcherKeys.Input.cancel.repeatsWhenHeld)
        #expect(!SwitcherKeys.Input.expand(members: 0).repeatsWhenHeld)
        #expect(!SwitcherKeys.Input.pick.repeatsWhenHeld)
    }
}

@Suite("Skipping apps that do not answer")
struct BusyAppsTests {
    /// A launching app fails or times out on Accessibility calls until it is ready; skipping it then hid
    /// its first window from the switcher.
    @Test("an app in its first ten seconds is never skipped")
    func launchingAppNotSkipped() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100, runningFor: 1)
        #expect(!busy.isBusy(7, at: 100.5))
    }

    @Test("an app running longer, or for an unknown time, is skipped")
    func runningAppSkipped() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100, runningFor: 60)
        busy.markBusy(8, at: 100, runningFor: nil)
        #expect(busy.isBusy(7, at: 100.5))
        #expect(busy.isBusy(8, at: 100.5))
    }

    @Test("an app that timed out is skipped for two seconds")
    func skippedForAWhile() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        #expect(busy.isBusy(7, at: 101.9))
        #expect(!busy.isBusy(7, at: 102.1))
        #expect(!busy.isBusy(8, at: 101))
    }

    @Test("an app that keeps timing out is skipped longer each time, up to ten seconds")
    func backsOff() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)        // 2 s
        busy.markBusy(7, at: 102.5)      // 4 s
        #expect(busy.isBusy(7, at: 106.4))
        busy.markBusy(7, at: 107)        // 8 s
        busy.markBusy(7, at: 115.5)      // capped at 10 s
        #expect(busy.isBusy(7, at: 125.4))
        #expect(!busy.isBusy(7, at: 125.6))
    }

    @Test("an app that answers again starts over")
    func answeringResets() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        busy.markBusy(7, at: 103)
        busy.markResponsive(7)
        busy.markBusy(7, at: 110)
        #expect(!busy.isBusy(7, at: 112.1))
    }

    /// One slow answer while Jan closed windows hid Claude's visible window from ⌘⇥ until he clicked it.
    @Test("a busy app with a window on screen is still asked")
    func appOnScreenStillAsked() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        #expect(!busy.skips(7, at: 101, showingWindow: true))
        #expect(busy.skips(7, at: 101, showingWindow: false))
        #expect(!busy.skips(7, at: 102.1, showingWindow: false))
    }

    /// Asking a hung app on every ⌘⇥ would cost a timeout each time and still list nothing.
    @Test("a visible app that times out again is skipped like any other")
    func visibleAppBacksOffWhenHung() {
        var busy = BusyApps<Int32>()
        busy.markBusy(7, at: 100)
        busy.markBusy(7, at: 101)
        #expect(busy.skips(7, at: 102, showingWindow: true))
        busy.markResponsive(7)
        busy.markBusy(7, at: 110)
        #expect(!busy.skips(7, at: 111, showingWindow: true))
    }
}

@Suite("Placing a tile's app icons on its picture's corner")
struct CornerIconTests {
    let picture = CGRect(x: 8, y: 20, width: 220, height: 124)
    let tile = CGRect(x: 0, y: 0, width: 236, height: 160)

    @Test("one icon overlaps the picture's bottom-right corner, inside the tile")
    func oneIcon() {
        let frames = cornerIconFrames(count: 1, picture: picture, size: 44, within: tile)
        #expect(frames.count == 1)
        #expect(frames[0].contains(CGPoint(x: picture.maxX - 1, y: picture.minY + 1)))
        #expect(tile.contains(frames[0]))
    }

    @Test("a group's icons sit side by side, ending at the corner")
    func groupIcons() {
        let frames = cornerIconFrames(count: 3, picture: picture, size: 44, within: tile)
        #expect(frames.count == 3)
        #expect(frames.map(\.minX) == frames.map(\.minX).sorted())
        for (left, right) in zip(frames, frames.dropFirst()) { #expect(left.maxX <= right.minX) }
        #expect(frames.last == cornerIconFrames(count: 1, picture: picture, size: 44, within: tile).first)
    }

    @Test("icons never leave the tile, even for a small picture")
    func smallPicture() {
        let small = CGRect(x: 100, y: 60, width: 30, height: 30)
        for frame in cornerIconFrames(count: 4, picture: small, size: 44, within: tile) { #expect(tile.contains(frame)) }
    }
}
