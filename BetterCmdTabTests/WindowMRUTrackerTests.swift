import AppKit
import Testing
@testable import BetterCmdTab

/// Covers the flat cross-app window-recency sort (`.mruWindows`) backed by
/// `WindowMRUTracker.globalOrder`. The per-app `sortRows(forPid:)` path shares
/// the same ranking shape; these focus on the global sort the feature adds.
///
/// Rows are built with a real `cgWindowID` and `window: nil` so the sort reads
/// the id directly — no live AX messaging. `NSRunningApplication.current` backs
/// every row; the global sort ignores pid, so the same app is fine throughout.
@MainActor
@Suite("WindowMRUTracker global sort")
struct WindowMRUTrackerTests {

    private func row(_ wid: CGWindowID, title: String = "") -> SwitcherRow {
        SwitcherRow(app: .current, window: nil, windowTitle: title, isMinimized: false, cgWindowID: wid)
    }

    @Test("orders windows by recency, newest first")
    func ordersByRecency() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        tracker.bump(pid: 1, wid: 30)
        // globalOrder is now [30, 20, 10] — most recent first.
        let sorted = tracker.sortRowsGlobally([row(10), row(20), row(30)])
        #expect(sorted.map(\.cgWindowID) == [30, 20, 10])
    }

    @Test("re-focusing a window moves it to the front")
    func reBumpMovesToFront() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        tracker.bump(pid: 1, wid: 10) // 10 focused again → ahead of 20
        let sorted = tracker.sortRowsGlobally([row(20), row(10)])
        #expect(sorted.map(\.cgWindowID) == [10, 20])
    }

    @Test("windows interleave across apps by focus time")
    func interleavesAcrossApps() {
        let tracker = WindowMRUTracker()
        // App 1 owns 10 & 11, app 2 owns 20 & 21; focus order interleaves them.
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        tracker.bump(pid: 1, wid: 11)
        tracker.bump(pid: 2, wid: 21)
        // globalOrder [21, 11, 20, 10] — not grouped by app.
        let rows = [row(10), row(11), row(20), row(21)]
        let sorted = tracker.sortRowsGlobally(rows)
        #expect(sorted.map(\.cgWindowID) == [21, 11, 20, 10])
    }

    @Test("unseen windows sink to the back, keeping their incoming order")
    func unknownWindowsToBack() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        // 99 and 88 were never focused → rank Int.max, stable on original offset.
        let sorted = tracker.sortRowsGlobally([row(99), row(10), row(88)])
        #expect(sorted.map(\.cgWindowID) == [10, 99, 88])
    }

    @Test("windowless rows sink to the back, stable among themselves")
    func windowlessRowsToBack() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        let rows = [row(0, title: "wl1"), row(10), row(0, title: "wl2"), row(20)]
        let sorted = tracker.sortRowsGlobally(rows)
        #expect(sorted.map(\.cgWindowID) == [20, 10, 0, 0])
        // The two windowless rows keep their incoming relative order.
        #expect(sorted[2].windowTitle == "wl1")
        #expect(sorted[3].windowTitle == "wl2")
    }

    @Test("closed windows in the order are ignored")
    func deadIdsPruned() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        tracker.bump(pid: 1, wid: 30)
        // 20's window has since closed — only 10 and 30 remain on screen.
        let sorted = tracker.sortRowsGlobally([row(10), row(30)])
        #expect(sorted.map(\.cgWindowID) == [30, 10])
    }

    @Test("sorting a filtered row set does not erase recency of hidden live windows")
    func filteredSortKeepsHiddenWindowRecency() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 1, wid: 20)
        tracker.bump(pid: 1, wid: 30)
        // globalOrder [30, 20, 10]. A Current-Space-only (or hide-minimized)
        // pass filters 20's live window out of the rows for this sort.
        _ = tracker.sortRowsGlobally([row(10), row(30)])
        // Back in view: 20's recency must have survived the filtered sort.
        let sorted = tracker.sortRowsGlobally([row(10), row(20), row(30)])
        #expect(sorted.map(\.cgWindowID) == [30, 20, 10])
    }

    @Test("per-app sort keeps recency of windows filtered from the row set")
    func perAppFilteredSortKeepsRecency() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 1, wid: 20)
        tracker.bump(pid: 1, wid: 30)
        // order[1] == [30, 20, 10]; 20 is hidden from this Cmd+` pass.
        _ = tracker.sortRows([row(10), row(30)], forPid: 1)
        let sorted = tracker.sortRows([row(10), row(20), row(30)], forPid: 1)
        #expect(sorted.map(\.cgWindowID) == [30, 20, 10])
    }

    @Test("empty order leaves rows untouched")
    func emptyOrderIsIdentity() {
        let tracker = WindowMRUTracker()
        let sorted = tracker.sortRowsGlobally([row(10), row(20)])
        #expect(sorted.map(\.cgWindowID) == [10, 20])
    }

    @Test("a single row is returned unchanged")
    func singleRowUnchanged() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 10)
        let sorted = tracker.sortRowsGlobally([row(10)])
        #expect(sorted.map(\.cgWindowID) == [10])
    }

    @Test("wid 0 is never recorded in the order")
    func zeroWidNotRecorded() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 0) // ignored by bump's guard
        tracker.bump(pid: 1, wid: 10)
        // Only 10 is ranked; the windowless row stays behind it.
        let sorted = tracker.sortRowsGlobally([row(0, title: "wl"), row(10)])
        #expect(sorted.map(\.cgWindowID) == [10, 0])
    }

    // MARK: - Per-app run sort (`sortRowsWithinAppRuns`, #83)

    @Test("run detection finds maximal same-pid windowed runs of length ≥ 2")
    func runRangesDetected() {
        let ranges = WindowMRUTracker.windowRunRanges(
            pids: [1, 1, 2, 1, 1, 1],
            windowed: [true, true, true, true, true, true]
        )
        #expect(ranges == [0..<2, 3..<6])
    }

    @Test("a windowless row splits its app's run")
    func runRangesSplitByWindowless() {
        let ranges = WindowMRUTracker.windowRunRanges(
            pids: [1, 1, 1, 1],
            windowed: [true, false, true, true]
        )
        #expect(ranges == [2..<4])
    }

    @Test("nil pids and single-row runs produce no ranges")
    func runRangesSkipNilAndSingles() {
        let ranges = WindowMRUTracker.windowRunRanges(
            pids: [nil, 1, 2, 2, nil],
            windowed: [false, true, true, true, false]
        )
        #expect(ranges == [2..<4])
    }

    @Test("per-app run sort floats the app's MRU window to the run's front")
    func runSortFloatsMRUWindow() {
        let tracker = WindowMRUTracker()
        let pid = NSRunningApplication.current.pid
        tracker.bump(pid: pid, wid: 30)
        tracker.bump(pid: pid, wid: 20) // 20 focused last
        // Scan order [10, 20, 30] → recency floats 20, unseen 10 sinks.
        let sorted = tracker.sortRowsWithinAppRuns([row(10), row(20), row(30)])
        #expect(sorted.map(\.cgWindowID) == [20, 30, 10])
    }

    @Test("per-app run sort leaves apps the tracker never saw untouched")
    func runSortUnseenAppUntouched() {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 999_999, wid: 77) // recency known only for another app
        let sorted = tracker.sortRowsWithinAppRuns([row(10), row(20)])
        #expect(sorted.map(\.cgWindowID) == [10, 20])
    }
}

/// Focus the tracker observes (`noteFocus`, `noteChordAnchor`) against windows picked in the
/// switcher (`bump`). App 1 owns 10 to 13, app 2 owns 20, app 3 owns 30 and 31,
/// app 5 owns 50. `now` is passed in, so no case waits.
@MainActor
@Suite("WindowMRUTracker observed focus")
struct WindowMRUTrackerObservedFocusTests {

    private func row(_ wid: CGWindowID) -> SwitcherRow {
        SwitcherRow(app: .current, window: nil, windowTitle: "", isMinimized: false, cgWindowID: wid)
    }

    /// The flat order of `wids`, newest first; never-ranked ones follow in ascending order.
    private func order(_ tracker: WindowMRUTracker, _ wids: [CGWindowID]) -> [CGWindowID] {
        tracker.sortRowsGlobally(wids.sorted().map(row)).map(\.cgWindowID)
    }

    /// Used in the order 11, 10, 20: the flat order is [20, 10, 11].
    private func seeded() -> WindowMRUTracker {
        let tracker = WindowMRUTracker()
        tracker.bump(pid: 1, wid: 11)
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        return tracker
    }

    @Test("a window passed through while its app comes forward goes back to its position")
    func passedThroughSiblingGoesBack() {
        let tracker = seeded()
        // From 20, app 1 comes forward showing 11, and its new window 12 takes over 0.7 s later.
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 100.7)
        // The window used before, 20, is next, not the one that flashed by.
        #expect(order(tracker, [10, 11, 12, 20]) == [12, 20, 10, 11])
        // Among its app's windows 11 is still the previous one.
        #expect(tracker.sortRows([row(10), row(11), row(12)], forPid: 1).map(\.cgWindowID) == [12, 11, 10])
    }

    @Test("a new app passed through on the way to another goes behind the window used before")
    func passedThroughNewAppGoesBehindOrigin() {
        let tracker = seeded()
        // From 20, app 3 launches and leads for 1.9 s, then app 1's window 10 takes focus.
        tracker.noteFocus(pid: 3, wid: 30, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 10, isFrontmost: true, now: 101.9)
        #expect(order(tracker, [10, 11, 20, 30]) == [10, 20, 30, 11])
    }

    @Test("windows passed through one after another line up behind the window used before")
    func chainedTransits() {
        let tracker = seeded()
        tracker.noteFocus(pid: 3, wid: 30, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 3, wid: 31, isFrontmost: true, now: 100.5)
        tracker.noteFocus(pid: 1, wid: 10, isFrontmost: true, now: 101)
        #expect(order(tracker, [10, 11, 20, 30, 31]) == [10, 20, 31, 30, 11])
    }

    @Test("a window returned to for a moment stays ahead of the one passed through after it")
    func briefReturnKeepsItsPlace() {
        let tracker = seeded()
        // 50 was used last, 20 before it. Back on 20 for 1.2 s, then app 1 comes forward
        // showing 11 and opens 12.
        tracker.bump(pid: 5, wid: 50)
        tracker.noteFocus(pid: 2, wid: 20, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 101.2)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 102.6)
        #expect(order(tracker, [10, 11, 12, 20, 50]) == [12, 20, 50, 10, 11])
    }

    @Test("an app that comes back showing its last window, then a new one, leaves the app used since next")
    func returningAppShowsLastWindowFirst() {
        let tracker = seeded()
        // 10 in use, then 20 picked in the switcher. App 1 comes forward: 10 for 0.6 s, then new 12.
        tracker.bump(pid: 1, wid: 10)
        tracker.bump(pid: 2, wid: 20)
        tracker.noteFocus(pid: 1, wid: 10, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 100.6)
        #expect(order(tracker, [10, 11, 12, 20]) == [12, 20, 10, 11])
    }

    @Test("a window used longer than the transit window keeps its place")
    func usedWindowStays() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 100 + WindowMRUTracker.transitWindow)
        #expect(order(tracker, [10, 11, 12, 20]) == [12, 11, 20, 10])
    }

    @Test("going back to the window used before leaves the one glanced at next")
    func bounceBack() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 2, wid: 20, isFrontmost: true, now: 100.5)
        #expect(order(tracker, [10, 11, 20]) == [20, 11, 10])
    }

    @Test("a window returned to after a glance is not undone by another app")
    func returnAfterGlanceIsUse() {
        let tracker = seeded()
        // From 20: a glance at 30, back to 20, then on to 10, all within the transit window.
        tracker.noteFocus(pid: 3, wid: 30, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 2, wid: 20, isFrontmost: true, now: 100.5)
        tracker.noteFocus(pid: 1, wid: 10, isFrontmost: true, now: 101)
        #expect(order(tracker, [10, 11, 20, 30]) == [10, 20, 30, 11])
    }

    @Test("a window picked in the switcher is never passed through")
    func pickedWindowStays() {
        let tracker = seeded()
        tracker.bump(pid: 1, wid: 11)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 100)
        #expect(order(tracker, [10, 11, 12, 20]) == [12, 11, 20, 10])
    }

    @Test("the window the switcher was opened from stays right behind the pick")
    func pickFromPassedThroughWindow() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true)
        tracker.bump(pid: 1, wid: 10)
        #expect(order(tracker, [10, 11, 20]) == [10, 11, 20])
    }

    @Test("a never-ranked window passed through ranks behind the window used before")
    func unrankedTransit() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 13, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 100.3)
        #expect(order(tracker, [10, 11, 12, 13, 20]) == [12, 20, 13, 10, 11])
    }

    @Test("the same window focused again does not restart its transit window")
    func repeatedFocusKeepsFirstTime() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100 + WindowMRUTracker.transitWindow - 0.1)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 100 + WindowMRUTracker.transitWindow + 0.5)
        #expect(order(tracker, [11, 12, 20]) == [12, 11, 20])
    }

    @Test("a sheet over the window in use does not undo it")
    func sheetKeepsItsWindowNext() {
        let tracker = seeded()
        // 11 takes focus, and a sheet of the same app opens over it a second later.
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 1, wid: 15, isFrontmost: true, isStandard: false, now: 101)
        #expect(order(tracker, [10, 11, 15, 20]) == [15, 11, 20, 10])
        // The sheet closes: its window leads again.
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 110)
        #expect(order(tracker, [10, 11, 15, 20]) == [11, 15, 20, 10])
    }

    @Test("a dialog of another app does not undo the window in use")
    func foreignDialogKeepsTheWindowNext() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteFocus(pid: 4, wid: 40, isFrontmost: true, isStandard: false, now: 101)
        #expect(order(tracker, [10, 11, 20, 40]) == [40, 11, 20, 10])
    }

    @Test("a sheet passed through goes behind the window used before it")
    func sheetPassedThrough() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 15, isFrontmost: true, isStandard: false, now: 100)
        tracker.noteFocus(pid: 1, wid: 10, isFrontmost: true, now: 101)
        #expect(order(tracker, [10, 11, 15, 20]) == [10, 20, 15, 11])
    }

    @Test("a chord anchor whose focus change was missed still undoes the window passed through")
    func anchorUndoesPassedThroughWindow() {
        let tracker = seeded()
        // From 20, app 1 comes forward showing 11. Its new window 12 is found at chord start only.
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteChordAnchor(pid: 1, wid: 12, isStandard: true, now: 100.7)
        #expect(order(tracker, [10, 11, 12, 20]) == [12, 20, 10, 11])
    }

    @Test("a chord anchor is not undone by the window that takes focus after it")
    func anchorIsUse() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteChordAnchor(pid: 1, wid: 11, isStandard: true, now: 100.5)
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: true, now: 101)
        #expect(order(tracker, [10, 11, 12, 20]) == [12, 11, 20, 10])
    }

    @Test("a sheet found at chord start does not undo the window in use")
    func anchorSheetKeepsItsWindowNext() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteChordAnchor(pid: 1, wid: 15, isStandard: false, now: 101)
        #expect(order(tracker, [10, 11, 15, 20]) == [15, 11, 20, 10])
    }

    @Test("a chord anchor that is the window used before leaves the one glanced at next")
    func anchorBounceBack() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: true, now: 100)
        tracker.noteChordAnchor(pid: 2, wid: 20, isStandard: true, now: 100.5)
        #expect(order(tracker, [10, 11, 20]) == [20, 11, 10])
    }

    @Test("a focus change in an app that is not frontmost stays behind windows used since")
    func backgroundFocusTakesAppSlot() {
        let tracker = seeded()
        // App 1's window 11 takes focus while app 2 is frontmost.
        tracker.noteFocus(pid: 1, wid: 11, isFrontmost: false)
        #expect(order(tracker, [10, 11, 20]) == [20, 11, 10])
        #expect(tracker.sortRows([row(10), row(11)], forPid: 1).map(\.cgWindowID) == [11, 10])
    }

    @Test("a new window of a background app joins its app's slot")
    func backgroundNewWindow() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 12, isFrontmost: false)
        #expect(order(tracker, [10, 11, 12, 20]) == [20, 12, 10, 11])
    }

    @Test("a background window of an app with no ranked window stays unranked")
    func backgroundWindowOfUnknownApp() {
        let tracker = seeded()
        tracker.noteFocus(pid: 3, wid: 30, isFrontmost: false)
        tracker.noteFocus(pid: 3, wid: 9, isFrontmost: false)
        #expect(order(tracker, [9, 10, 11, 20, 30]) == [20, 10, 11, 9, 30])
    }

    @Test("a background window already ahead of its app's windows does not move")
    func backgroundWindowAlreadyAhead() {
        let tracker = seeded()
        tracker.noteFocus(pid: 1, wid: 10, isFrontmost: false)
        #expect(order(tracker, [10, 11, 20]) == [20, 10, 11])
    }
}
