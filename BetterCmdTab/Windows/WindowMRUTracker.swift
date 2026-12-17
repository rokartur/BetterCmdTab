import AppKit
import ApplicationServices
import CoreGraphics

/// Per-app most-recently-used ordering of window CGWindowIDs.
///
/// CGWindowList z-order roughly reflects per-app window recency, but it lags
/// briefly after our own raise and can reshuffle after Mission Control /
/// Space changes. Cmd+` needs deterministic "previous window" semantics —
/// same idea as MRUTracker has for apps — so window picks are sourced from
/// this tracker, with z-order as the tail fallback for windows we have not
/// yet observed.
@MainActor
final class WindowMRUTracker {
    private var order: [pid_t: [CGWindowID]] = [:]
    /// Flat cross-app window recency, newest first, backing the `.mruWindows`
    /// sort order. Maintained alongside the per-app `order` map by `bump` and
    /// `noteFocus`.
    /// Ids of a terminated app are purged by the termination observer;
    /// `globalCap` bounds growth from windows that close while their app
    /// lives (dead ids never match a live row, so they are harmless to rank).
    private var globalOrder: [CGWindowID] = []
    private let globalCap = 200
    private var termObserver: NSObjectProtocol?
    /// Hard ceiling on remembered windows per app. `bump` only ever prepends,
    /// so without a cap a long-running app that opens and closes many windows
    /// would accumulate dead CGWindowIDs for its whole lifetime. This cap
    /// (plus removal on app termination) is the only cleanup — the rows
    /// reaching `sortRows` are display-filtered, so pruning against them
    /// would erase recency of live windows (see `sortRows(_:by:)`).
    private let perAppCap = 64

    func start() {
        guard termObserver == nil else { return }
        let nc = NSWorkspace.shared.notificationCenter
        termObserver = nc.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.pid
            MainActor.assumeIsolated {
                guard let self else { return }
                // Confirmed-dead purge: the app is gone, so every window we
                // remembered for it is too.
                if let dead = self.order.removeValue(forKey: pid), !dead.isEmpty {
                    let deadSet = Set(dead)
                    self.globalOrder.removeAll { deadSet.contains($0) }
                }
                if self.transit?.pid == pid { self.transit = nil }
            }
        }
    }

    func stop() {
        if let termObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(termObserver)
            self.termObserver = nil
        }
    }

    nonisolated deinit {
        tearDownOnMainActor { stop() }
    }

    /// A window the user picked in the switcher: most recent in its app and overall.
    /// The window the switcher was opened from stays right behind it, however briefly it led.
    func bump(pid: pid_t, wid: CGWindowID) {
        guard wid != 0 else { return }
        promoteWithinApp(pid: pid, wid: wid)
        promoteGlobally(wid)
        transit = nil
    }

    /// The window found focused when a chord starts (#85). It is where the user is, the
    /// same as a pick, so nothing undoes it. Its own focus change may never have been
    /// observed, so it first undoes the leader that change would have undone.
    func noteChordAnchor(
        pid: pid_t, wid: CGWindowID, isStandard: Bool,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard wid != 0 else { return }
        let isReturn = globalOrder.count > 1 && globalOrder[1] == wid
        if globalOrder.first != wid, !isReturn, isStandard { undoPassedThroughWindow(replacedBy: pid, now: now) }
        bump(pid: pid, wid: wid)
    }

    /// The window that leads the flat order because it took focus on its own, not
    /// because it was picked in the switcher: when it took the lead, the position it
    /// held before (nil for a window that had none), and whether it was the window
    /// right behind the leader, the one the user came from.
    private var transit: (pid: pid_t, wid: CGWindowID, at: TimeInterval, previousIndex: Int?, isReturn: Bool)?
    /// A window that led for less than this before another one took focus was passed
    /// through, not used: the last window an app shows while it comes forward, an app
    /// that launched or took over when a window closed, a dialog that opened and closed.
    static let transitWindow: TimeInterval = 3

    /// A focus change the tracker observed. The frontmost app's window becomes the
    /// most recent one. A window of any other app was not used by the user: it takes
    /// the place of its app's most recent window, and stays behind every window used since.
    ///
    /// `isStandard` is false for a sheet, a dialog or a panel. Such a window opens over
    /// the window in use, so it undoes nothing: that window stays right behind it.
    func noteFocus(
        pid: pid_t, wid: CGWindowID, isFrontmost: Bool, isStandard: Bool = true,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        guard wid != 0 else { return }
        guard isFrontmost else {
            let siblings = Set(order[pid] ?? []).subtracting([wid])
            promoteWithinApp(pid: pid, wid: wid)
            guard let slot = globalOrder.firstIndex(where: siblings.contains) else { return }
            if let current = globalOrder.firstIndex(of: wid), current < slot { return }
            globalOrder.removeAll { $0 == wid }
            globalOrder.insert(wid, at: slot)
            return
        }
        guard globalOrder.first != wid else {
            promoteWithinApp(pid: pid, wid: wid)
            return
        }
        // Back to the window used before the leader: the one glanced at stays the next switch.
        let isReturn = globalOrder.count > 1 && globalOrder[1] == wid
        if !isReturn, isStandard { undoPassedThroughWindow(replacedBy: pid, now: now) }
        let previousIndex = globalOrder.firstIndex(of: wid)
        promoteWithinApp(pid: pid, wid: wid)
        promoteGlobally(wid)
        transit = (pid, wid, now, previousIndex, isReturn)
    }

    /// Undoes the leading window's promotion when a window of `pid` takes focus within
    /// `transitWindow`: it goes back to the position it held, so the next quick switch
    /// returns to the window the user came from. A window that had no position goes
    /// right behind that one. Its place among its app's windows stays.
    ///
    /// A leader the user returned to is undone only by a window of its own app: an app
    /// that comes forward shows its last window before the one the user is after. Moving
    /// on to another app leaves it ahead of the window glanced at before the return.
    private func undoPassedThroughWindow(replacedBy pid: pid_t, now: TimeInterval) {
        guard let transit, now - transit.at < Self.transitWindow,
              globalOrder.count > 1, globalOrder[0] == transit.wid,
              transit.pid == pid || !transit.isReturn else { return }
        globalOrder.removeFirst()
        globalOrder.insert(transit.wid, at: min(transit.previousIndex ?? 1, globalOrder.count))
    }

    private func promoteWithinApp(pid: pid_t, wid: CGWindowID) {
        var list = order[pid] ?? []
        list.removeAll { $0 == wid }
        list.insert(wid, at: 0)
        if list.count > perAppCap { list.removeLast(list.count - perAppCap) }
        order[pid] = list
    }

    private func promoteGlobally(_ wid: CGWindowID) {
        globalOrder.removeAll { $0 == wid }
        globalOrder.insert(wid, at: 0)
        if globalOrder.count > globalCap { globalOrder.removeLast(globalOrder.count - globalCap) }
    }

    /// Resolve the pid's focused window via blocking AX queries: its CGWindowID,
    /// and whether it is a standard window (see `noteFocus`).
    /// `nonisolated` so callers can run it off the main thread — the AX calls
    /// here can stall for the full messaging timeout if the target app is
    /// unresponsive, which must never happen on the main run loop.
    nonisolated static func focusedWindow(pid: pid_t) -> (wid: CGWindowID, isStandard: Bool) {
        let axApp = AXUIElementCreateApplication(pid)
        // Same budget as `Activator.focusedWindow`. This runs off-main, and
        // 0.05 s lost to apps that answer in 40-55 ms while they activate.
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focusedVal = focused,
              CFGetTypeID(focusedVal) == AXUIElementGetTypeID() else { return (0, false) }
        let window = focusedVal as! AXUIElement
        return (PrivateAPI.cgWindowId(of: window), isStandardWindow(window, timeout: 0.25))
    }

    /// Whether `window` has the standard-window subrole. False when the app does
    /// not answer, so an unknown window undoes nothing.
    nonisolated static func isStandardWindow(_ window: AXUIElement, timeout: Float) -> Bool {
        // The app element's timeout is not inherited by the window it handed back.
        AXUIElementSetMessagingTimeout(window, timeout)
        var subrole: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXSubroleAttribute as CFString, &subrole) == .success else { return false }
        return subrole as? String == kAXStandardWindowSubrole as String
    }

    /// Re-orders `rows` so MRU-known windows come first in MRU order; unknown
    /// windows (or windowless placeholder rows) follow in their original
    /// position. Caller passes rows already filtered to a single pid.
    func sortRows(_ rows: [SwitcherRow], forPid pid: pid_t) -> [SwitcherRow] {
        guard let list = order[pid], !list.isEmpty, rows.count > 1 else { return rows }
        return sortRows(rows, by: list)
    }

    /// Re-orders each contiguous run of same-pid windowed rows by that app's
    /// per-app recency (`sortRows(forPid:)`), leaving run boundaries and every
    /// other row in place. The app-grouped sorts (.mru / alphabetical / launch
    /// order) apply this so each app's leading row — the one the pid selection
    /// anchor lands on and a ⌘Tab app commit activates — is the app's most
    /// recently used window instead of the AX scan order (#83, #30). A run breaks
    /// only on a pid change or a windowless row — never on a status bucket, so the
    /// leading row can be a minimized one under every sort. Even with "move
    /// minimized windows to the bottom" on, one app can own both the last bucket-0
    /// row and the first bucket-1 row, and the run then straddles the boundary
    /// (apps A-visible, A-minimized, B-minimized sort to priorities 0,1,1 — order
    /// unchanged, so A's two rows stay adjacent and form one run). Under
    /// `.alphabetical` / `.launchOrder` the name/pid sort makes an app's rows
    /// contiguous across buckets outright. Recency alone then decides, and the
    /// leading row can be minimized (#159) — which is why `collapseToApplications`
    /// (and the fast-tap `primedAppTargetRow`) elect the run's first *visible*
    /// window rather than simply its first row while that preference is on.
    func sortRowsWithinAppRuns(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard !order.isEmpty, rows.count > 1 else { return rows }
        let ranges = Self.windowRunRanges(
            pids: rows.map(\.pid),
            windowed: rows.map { $0.window != nil || $0.cgWindowID != 0 }
        )
        guard !ranges.isEmpty else { return rows }
        var result = rows
        for range in ranges {
            guard let pid = result[range.lowerBound].pid, order[pid] != nil else { continue }
            result.replaceSubrange(range, with: sortRows(Array(result[range]), forPid: pid))
        }
        return result
    }

    /// Pure index-level core of `sortRowsWithinAppRuns`, split out so run
    /// detection is unit-testable without live AX rows: the maximal contiguous
    /// ranges (length ≥ 2) of windowed rows sharing one non-nil pid. A
    /// windowless row — or a different pid — ends the run it interrupts.
    static func windowRunRanges(pids: [pid_t?], windowed: [Bool]) -> [Range<Int>] {
        var ranges: [Range<Int>] = []
        var i = 0
        while i < pids.count {
            guard let pid = pids[i], windowed[i] else { i += 1; continue }
            var j = i + 1
            while j < pids.count, pids[j] == pid, windowed[j] { j += 1 }
            if j - i > 1 { ranges.append(i..<j) }
            i = j
        }
        return ranges
    }

    /// Re-orders `rows` by flat cross-app window recency (the `.mruWindows`
    /// sort): each window sorts by its rank in `globalOrder`, newest first,
    /// interleaving windows of different apps. Windowless rows (`cgWindowID == 0`)
    /// and windows never seen by the tracker fall to the back at `rank = Int.max`,
    /// keeping their incoming relative (app-MRU) order via the offset tiebreak.
    func sortRowsGlobally(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard !globalOrder.isEmpty, rows.count > 1 else { return rows }
        return sortRows(rows, by: globalOrder)
    }

    /// Shared core for the per-app and global sorts: rank `rows` by each
    /// window's position in `order` (newest first). Rows whose window is
    /// unknown or windowless (`cgWindowID == 0`) fall to the back at
    /// `rank = Int.max`, stable on their incoming offset. Callers guarantee
    /// `order` is non-empty and `rows.count > 1`.
    ///
    /// Deliberately does NOT prune `order` against `rows`: the incoming rows
    /// are display-filtered (Current-Space-only, hide-minimized, hide rules),
    /// so an id absent here may belong to a live window whose recency must
    /// survive. Closed windows' ids never match a row — harmless to ranking —
    /// and growth stays bounded by the caps plus the termination purge.
    private func sortRows(_ rows: [SwitcherRow], by order: [CGWindowID]) -> [SwitcherRow] {
        // Resolve each row's CGWindowID once for the rank lookup below. Prefer
        // the id resolved during the window scan; only fall back to a live
        // `_AXUIElementGetWindow` for rows that lack one.
        let rowWids = rows.enumerated().map { offset, row -> (wid: CGWindowID, offset: Int, row: SwitcherRow) in
            let wid = row.cgWindowID != 0 ? row.cgWindowID : (row.window.map { PrivateAPI.cgWindowId(of: $0) } ?? 0)
            return (wid, offset, row)
        }

        var rank: [CGWindowID: Int] = [:]
        rank.reserveCapacity(order.count)
        for (i, wid) in order.enumerated() { rank[wid] = i }

        let indexed = rowWids.map { wid, offset, row -> (rank: Int, original: Int, row: SwitcherRow) in
            let r = (wid != 0 ? rank[wid] : nil) ?? Int.max
            return (r, offset, row)
        }
        return indexed.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.original < rhs.original
        }.map { $0.row }
    }
}
