import AppKit
@preconcurrency import ApplicationServices
import os

/// File-scope mirror of the panel-visible state. The AX observer callback is a C
/// function pointer (`AXObserverCallback`) and so cannot reference a type's
/// stored member without "capturing context"; a global it can read freely. Set
/// and normally read only on the main run loop. A lock keeps the C callback safe
/// even if a future AX implementation invokes it from a different run loop.
private let axCatalogPanelVisible = OSAllocatedUnfairLock<Bool>(initialState: false)
/// Pids whose window titles changed since the last `rescanAppsWithChangedTitles`, global for the same reason.
private let axTitleChangedPids = OSAllocatedUnfairLock<Set<pid_t>>(initialState: [])

@MainActor
final class AppCatalogCache {
    struct AppCacheEntry {
        let app: NSRunningApplication
        let windows: [WindowInfo]
        let isRegular: Bool
    }

    /// One pid's result from the off-main snapshot pass: the windows plus the
    /// coverage memo (`expected` CG hint seen, `uncoverable` wids within it) to
    /// fold back into `pidCoverage` on the main completion.
    private struct BumpScan {
        var windows: [WindowInfo] = []
        var expected: Set<CGWindowID> = []
        var uncoverable: Set<CGWindowID> = []
        var isBusy = false
    }

    private(set) var entries: [pid_t: AppCacheEntry] = [:]
    /// True once at least one full off-main scan has landed in `entries`.
    /// Lets the reveal path tell "cache cold, never scanned" apart from
    /// "scanned, and the filters legitimately yield zero rows".
    private(set) var hasCompletedFullScan = false
    /// Whether the switcher panel is on screen. Title-change notifications are
    /// only acted on while this is true. Set via `setPanelVisible`.
    private var panelVisible = false
    private var pendingRefresh = false
    private var pendingBumps: Set<pid_t> = []
    /// One re-scan per pid once a live resize settles, not one per resize event.
    private var resizeBumps: [pid_t: DispatchWorkItem] = [:]
    /// Per-pid serialization for `bumpApps`. `snapshotQueue` is concurrent, so
    /// two bumps for the same pid can race — and since later snapshots can
    /// finish *before* earlier ones, the stale completion overwrites fresh
    /// data and the cache gets stuck (e.g. burst of 10 window creates ends
    /// with cache showing 5 because the slow first bump landed last). With
    /// in-flight tracking only one bump per pid runs at a time; any extra
    /// request collapses into a single "pending" slot that re-bumps once the
    /// current one finishes, so we always converge on the latest state.
    private var pidBumpInFlight: Set<pid_t> = []
    private var pidBumpPending: Set<pid_t> = []
    /// Monotonic generation stamped (on main) when a scan is dispatched or an
    /// entry is removed directly; completions only write a pid whose last
    /// write isn't newer. `pidBumpInFlight` serializes bump-vs-bump, but a
    /// full refresh runs concurrently with bumps — without this, a slow full
    /// scan landing late clobbers fresher per-pid bump results (e.g. re-adds
    /// a window a destroy-notification bump just removed while the panel is
    /// open). Stale records are purged in the full-refresh completion.
    private var scanGeneration: UInt64 = 0
    private var pidWriteGeneration: [pid_t: UInt64] = [:]
    /// Per-pid memo of the last brute-scan coverage result: the CG hint set seen
    /// and the wids within it that no AX window could cover. Reused on the next
    /// bump *only while the hint set is unchanged* — a chatty app re-firing AX
    /// notifications without a real window change keeps the same hint, so the
    /// memo lets `WindowEnumerator.needsBruteScan` skip the otherwise-repeated
    /// 256-id sweep. Any real window open/close changes the hint and re-arms a
    /// full sweep. Evicted with the pid's entry and on observer teardown.
    private var pidCoverage: [pid_t: (expected: Set<CGWindowID>, uncoverable: Set<CGWindowID>)] = [:]
    private var busyRescans = BusyRescanSchedule()
    private weak var mru: MRUTracker?
    private var observers: [NSObjectProtocol] = []
    private var unlockObserver: NSObjectProtocol?
    private var axObservers: [pid_t: AXObserver] = [:]
    private var axObserverFailures: Set<pid_t> = []
    /// Per-build tokens prevent an observer created for a terminated process from
    /// attaching after a pid is recycled and a newer install has started.
    private var axObserversInstalling: [pid_t: UInt64] = [:]
    private var nextAXObserverInstallToken: UInt64 = 0
    private var pendingOneShotCompletions: [() -> Void] = []
    private let snapshotQueue = DispatchQueue(label: "BetterCmdTab.snapshot", qos: .userInteractive, attributes: .concurrent)
    private let axInstallQueue = DispatchQueue(label: "BetterCmdTab.axInstall", qos: .utility, attributes: .concurrent)
    private var isRunning = false
    /// Invalidates completions from a prior start/stop lifetime. Dispatch queues
    /// cannot cancel an AX scan already executing, so every completion checks
    /// this token before touching state.
    private var lifecycleGeneration: UInt64 = 0

    /// AX notifications subscribed per running app. These cover the state
    /// changes that affect the switcher's *row set* (and their ordering):
    /// window add/remove, minimize/restore, focus change, hide/unhide.
    ///
    /// `kAXTitleChangedNotification` is the noisiest AX notification (browsers,
    /// terminals, editors fire it constantly), so it is handled specially: its
    /// callback only records the pid unless the panel is currently visible (see
    /// `handleAXNotification`). That keeps titles live *while the user is looking
    /// at the switcher*, and `rescanAppsWithChangedTitles` catches up the rest
    /// on open, without the idle window-scan churn of scanning on every change.
    nonisolated private static let axNotifications: [String] = [
        kAXWindowCreatedNotification as String,
        kAXUIElementDestroyedNotification as String,
        kAXWindowMiniaturizedNotification as String,
        kAXWindowDeminiaturizedNotification as String,
        kAXWindowResizedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        // Native window tabs (Finder/Safari/Terminal/…): switching a tab manually
        // makes that tab's window frontmost. Some apps post only main-window-
        // changed (not focused-window-changed) for that, so subscribe both and
        // route them the same — otherwise a manual native-tab switch wouldn't
        // re-order the switcher's window MRU.
        kAXMainWindowChangedNotification as String,
        kAXTitleChangedNotification as String,
        kAXApplicationHiddenNotification as String,
        kAXApplicationShownNotification as String,
    ]

    func start(mru: MRUTracker) {
        guard !isRunning else { return }
        isRunning = true
        lifecycleGeneration &+= 1
        self.mru = mru
        installWorkspaceObservers()
        installAXObserversForAllApps()
        scheduleFullRefresh()
    }

    /// Stop all event sources and make every queued completion stale. The
    /// controller normally calls this only during process termination, but a
    /// complete lifecycle boundary prevents a retained/stopped controller from
    /// continuing AX scans or repaint callbacks indefinitely.
    func stop() {
        guard isRunning else { return }
        isRunning = false
        lifecycleGeneration &+= 1
        panelVisible = false
        axCatalogPanelVisible.withLock { $0 = false }

        pendingRefresh = false
        pendingBumps.removeAll()
        for item in resizeBumps.values { item.cancel() }
        resizeBumps.removeAll()
        pidBumpInFlight.removeAll()
        pidBumpPending.removeAll()
        pendingOneShotCompletions.removeAll()
        onFocusChanged = nil
        onVisibleTitleChanged = nil

        let workspace = NSWorkspace.shared.notificationCenter
        for observer in observers { workspace.removeObserver(observer) }
        observers.removeAll()
        if let unlockObserver {
            DistributedNotificationCenter.default().removeObserver(unlockObserver)
            self.unlockObserver = nil
        }

        // Invalidate builds that have not attached yet, then detach every live
        // source on main. `uninstallAXObserver` performs the blocking server-side
        // notification removals on `axInstallQueue`.
        axObserversInstalling.removeAll()
        axObserverFailures.removeAll()
        for pid in Array(axObservers.keys) { uninstallAXObserver(forPid: pid) }

        entries.removeAll()
        hasCompletedFullScan = false
        pidCoverage.removeAll()
        busyRescans = BusyRescanSchedule()
        pidWriteGeneration.removeAll()
        mru = nil
    }

    func setPanelVisible(_ visible: Bool) {
        // Gates title-change handling: while the panel is hidden, title churn
        // (browsers/terminals fire it constantly) is only noted, so there is no
        // idle scan cost; while visible, titles are kept live (see
        // `handleAXNotification` / `kAXTitleChangedNotification`).
        panelVisible = visible
        axCatalogPanelVisible.withLock { $0 = visible }
    }

    /// Re-scans the apps whose titles changed since the last call, so an opening
    /// switcher shows current titles instead of the ones from the app's last activation.
    func rescanAppsWithChangedTitles() {
        let pids = axTitleChangedPids.withLock { pids in
            defer { pids.removeAll() }
            return pids
        }
        bumpApps(pids: pids)
    }

    func retryFailedAXObservers() {
        guard !axObserverFailures.isEmpty else { return }
        let failed = Set(axObserverFailures.filter { NSRunningApplication(processIdentifier: $0) != nil })
        axObserverFailures = failed
        for pid in failed { installAXObserver(forPid: pid) }
        bumpApps(pids: failed)
    }

    /// A completed cache cannot be empty while a regular app is running.
    var looksEmptyButAppsRunning: Bool {
        guard hasCompletedFullScan, entries.isEmpty else { return false }
        return Self.cacheLooksBroken(
            hasCompletedFullScan: hasCompletedFullScan,
            isEmpty: entries.isEmpty,
            hasRunningRegularApp: NSWorkspace.shared.runningApplications.contains {
                $0.activationPolicy == .regular
            }
        )
    }

    /// Pure seam for the cache invariant, without live WindowServer state.
    nonisolated static func cacheLooksBroken(
        hasCompletedFullScan: Bool,
        isEmpty: Bool,
        hasRunningRegularApp: Bool
    ) -> Bool {
        hasCompletedFullScan && isEmpty && hasRunningRegularApp
    }

    /// Pids that currently have at least one catalogued window, for the
    /// app-level primed filter (#112). `nil` until the first full scan lands:
    /// unknown window state must never hide an app, so callers treat nil as
    /// "everything windowed". Pure in-memory read — no AX calls.
    func windowedPids() -> Set<pid_t>? {
        guard hasCompletedFullScan else { return nil }
        var pids = Set<pid_t>(minimumCapacity: entries.count)
        for (pid, entry) in entries where !entry.windows.isEmpty {
            pids.insert(pid)
        }
        return pids
    }

    /// Regular apps by pid, `nil` until the first full scan lands. `activationPolicy`
    /// or `pid` on a live app is a LaunchServices XPC call, paid per running app on every switcher open.
    func regularApps() -> [pid_t: NSRunningApplication]? {
        guard hasCompletedFullScan else { return nil }
        return entries.compactMapValues { $0.isRegular ? $0.app : nil }
    }

    /// `filter` lets a per-shortcut override (#74) replace the global filter for
    /// this reveal; `nil` (the default) reads the global config, so every existing
    /// caller and every no-override reveal stays byte-identical.
    func rows(orderedBy mru: [pid_t], filter cfg: CatalogFilter.Config? = nil) -> [SwitcherRow] {
        let resolvedCfg = cfg ?? CatalogFilter.config()
        // Sweep terminated apps that the didTerminate workspace observer
        // hasn't reached yet (race: user hits Cmd+Q on a switcher row → row
        // stays visible with empty icon until the observer fires). Filtering
        // by isTerminated here closes the gap.
        for (pid, entry) in entries where entry.app.isTerminated {
            entries.removeValue(forKey: pid)
            IconCache.evict(pid)
        }

        var ordered: [AppCacheEntry] = []
        ordered.reserveCapacity(entries.count)
        var seen = Set<pid_t>()
        for pid in mru {
            if let entry = entries[pid] {
                ordered.append(entry)
                seen.insert(pid)
            }
        }
        // Apps absent from MRU (launched in the background and never activated, launchedAppsNearTop off):
        // dictionary order is nondeterministic and reshuffles on every cache
        // mutation, so sort by pid — stable and deterministic across refreshes.
        var remainder: [(pid: pid_t, entry: AppCacheEntry)] = []
        for (pid, entry) in entries where !seen.contains(pid) {
            remainder.append((pid, entry))
        }
        remainder.sort { $0.pid < $1.pid }
        for item in remainder {
            ordered.append(item.entry)
        }

        var result: [SwitcherRow] = []
        result.reserveCapacity(ordered.count * 2)
        for entry in ordered {
            if entry.windows.isEmpty {
                if entry.isRegular {
                    result.append(SwitcherRow(
                        app: entry.app,
                        window: nil,
                        windowTitle: "",
                        isMinimized: false
                    ))
                }
            } else {
                for window in entry.windows {
                    result.append(SwitcherRow.from(app: entry.app, window: window))
                }
            }
        }
        // Compute each row's status bucket once — `statusPriority` reads the
        // live `app.isHidden` (an ObjC call) — then sort the precomputed keys.
        // The old comparator called it twice per comparison (O(n log n) ObjC
        // queries); decorating up front makes it O(n). Tie-break on the
        // original offset keeps the order byte-identical to before.
        let sorted = result.enumerated()
            .map { (priority: Self.statusPriority($0.element,
                                                  sinkHiddenApps: resolvedCfg.sinkHiddenApps,
                                                  sinkMinimizedWindows: resolvedCfg.sinkMinimizedWindows),
                    offset: $0.offset, row: $0.element) }
            .sorted { lhs, rhs in
                if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
                return lhs.offset < rhs.offset
            }
            .map { $0.row }
        return CatalogFilter.filteredRows(sorted, resolvedCfg)
    }

    /// The one bucketing rule for the whole app: internal (not private) so the
    /// `.mruWindows` re-sort can re-apply it after its global shuffle, and
    /// `nonisolated` so the off-main cold path (`AppCatalog.snapshot`) shares it
    /// instead of mirroring it. No defaults for the two sink preferences —
    /// every caller must pass the live values, or rows sort one way here and
    /// another way on the next refresh.
    nonisolated static func statusPriority(_ row: SwitcherRow, sinkHiddenApps: Bool, sinkMinimizedWindows: Bool) -> Int {
        statusPriority(
            hasWindow: row.window != nil,
            isPlaceholder: row.isPlaceholder,
            isHidden: row.isHidden,
            isMinimized: row.isMinimized,
            sinkHiddenApps: sinkHiddenApps,
            sinkMinimizedWindows: sinkMinimizedWindows
        )
    }

    /// Pure core, split out (like `CatalogFilter.includes`) so bucketing is
    /// testable without a live `NSRunningApplication` (`isHidden` can't be faked
    /// for the test host).
    ///
    /// The two sink preferences are independent (#159). With `sinkHiddenApps`
    /// on (the default), windowless and hidden regular apps pool into one
    /// trailing "inactive" bucket: an app closing its last window can flip
    /// between "no window" and "hidden window" across AX refreshes (Electron
    /// apps hide rather than go windowless), and one bucket stops that flip from
    /// reordering it. Off, a hidden app keeps its MRU slot instead — so that
    /// same flip does move the app between buckets; the jitter is the accepted
    /// cost of opting out.
    ///
    /// With `sinkMinimizedWindows` on (also the default, matching the previous
    /// unconditional behavior) minimized windows sit in their own bucket just
    /// above the inactive one. Off, they keep their MRU slot — a user who
    /// minimizes rather than stacks windows doesn't want that to rewrite recency
    /// order. Windowless rows are bucket 2 regardless of either preference,
    /// except placeholders — `isPlaceholder` exempts a row from that windowless
    /// demotion only; a hidden or minimized placeholder still sinks like any
    /// other row.
    nonisolated static func statusPriority(hasWindow: Bool, isPlaceholder: Bool, isHidden: Bool, isMinimized: Bool, sinkHiddenApps: Bool, sinkMinimizedWindows: Bool) -> Int {
        if !hasWindow, !isPlaceholder { return 2 }
        if sinkHiddenApps, isHidden { return 2 }
        if sinkMinimizedWindows, isMinimized { return 1 }
        return 0
    }

    func recoverEmptyCatalog(completion: (() -> Void)? = nil) {
        guard isRunning else { return }
        if !pendingRefresh {
            for pid in Array(axObservers.keys) { uninstallAXObserver(forPid: pid) }
            installAXObserversForAllApps()
        }
        scheduleFullRefresh(completion: completion)
    }

    func scheduleFullRefresh(completion: (() -> Void)? = nil) {
        guard isRunning else { return }
        if let completion { pendingOneShotCompletions.append(completion) }
        guard !pendingRefresh else { return }
        pendingRefresh = true
        scanGeneration += 1
        let gen = scanGeneration
        let lifecycle = lifecycleGeneration
        let previous = entries
        snapshotQueue.async { [weak self] in
            let (fresh, busyPids) = Self.computeEntries(previous: previous)
            DispatchQueue.main.async {
                guard let self, self.isRunning,
                      lifecycle == self.lifecycleGeneration else { return }
                // Merge per pid instead of replacing wholesale: skip any pid a
                // newer-generation write (a bump dispatched after this scan)
                // already updated or removed — its data is fresher than ours.
                for (pid, entry) in fresh where (self.pidWriteGeneration[pid] ?? 0) <= gen {
                    self.entries[pid] = entry
                    self.pidWriteGeneration[pid] = gen
                }
                for (pid, _) in self.entries
                where fresh[pid] == nil && (self.pidWriteGeneration[pid] ?? 0) <= gen {
                    self.entries.removeValue(forKey: pid)
                }
                for pid in Set(fresh.keys).union(busyPids) { self.noteScan(pid: pid, isBusy: busyPids.contains(pid)) }
                self.hasCompletedFullScan = true
                // Drop coverage memos for pids the merged cache no longer lists
                // (terminated apps a missed observer teardown left behind); the
                // memo stays valid across refresh otherwise — it's keyed on the
                // CG hint, which a refresh doesn't change — so live uncoverable
                // pids don't pay a needless re-sweep.
                self.pidCoverage = self.pidCoverage.filter { self.entries.keys.contains($0.key) }
                // Purge generation records nothing in flight can still write:
                // refreshes are serialized by `pendingRefresh`, bumps are
                // tracked in `pidBumpInFlight`, and anything dispatched later
                // gets a higher generation anyway.
                self.pidWriteGeneration = self.pidWriteGeneration.filter {
                    self.entries[$0.key] != nil || self.pidBumpInFlight.contains($0.key)
                }
                self.pendingRefresh = false
                // Warm the most-recently-used app icons off the show path so the
                // first reveal doesn't flatten them synchronously on main (see
                // IconCache.prewarm). MRU order first so the apps most likely to
                // top the panel warm first. Skip while the panel is up: its
                // visible rows are already cached, so this would only flatten
                // off-screen apps and compete with the live session.
                if !self.panelVisible {
                    let mruOrder = self.mru?.order ?? []
                    let inMru = Set(mruOrder)
                    let ordered = mruOrder.filter { fresh.keys.contains($0) }
                        + fresh.keys.filter { !inMru.contains($0) }
                    IconCache.prewarm(pids: ordered)
                }
                let pending = self.pendingOneShotCompletions
                self.pendingOneShotCompletions.removeAll()
                for cb in pending { cb() }
            }
        }
    }

    nonisolated private static func computeEntries(previous: [pid_t: AppCacheEntry]) -> (entries: [pid_t: AppCacheEntry], busyPids: Set<pid_t>) {
        // Self is included so the Settings window shows up in the switcher; the
        // windowless switcher panel is filtered out by WindowEnumerator
        // (non-standard AX subrole) and the accessory rule then drops self when
        // no Settings window is open.
        let candidates = NSWorkspace.shared.runningApplications.filter(canHaveSwitchableWindows)
        let count = candidates.count
        guard count > 0 else { return ([:], []) }

        let cgSnapshot = WindowEnumerator.snapshotCGWindowMap()

        var scanBuffer = [(windows: [WindowInfo], isBusy: Bool)](repeating: ([], false), count: count)
        scanBuffer.withUnsafeMutableBufferPointer { buffer in
            let output = DisjointWriteBuffer(buffer)
            DispatchQueue.concurrentPerform(iterations: count) { index in
                let app = candidates[index]
                let pid = app.pid
                let result = WindowEnumerator.enumerate(
                    forPid: pid,
                    isRegularApp: app.activationPolicy == .regular,
                    expectedCGWindowIDs: cgSnapshot.ids(for: pid),
                    cgZOrder: cgSnapshot.zOrder(for: pid),
                    nonNormalLayerWids: cgSnapshot.nonNormalLayer(for: pid),
                    onscreenWids: cgSnapshot.onscreen(for: pid),
                    previous: previous[pid]?.windows ?? []
                )
                output.set((result.windows, result.isBusy), at: index)
            }
        }

        var dict: [pid_t: AppCacheEntry] = [:]
        dict.reserveCapacity(count)
        var busyPids = Set<pid_t>()
        for index in 0..<count {
            let app = candidates[index]
            let windows = scanBuffer[index].windows
            if scanBuffer[index].isBusy { busyPids.insert(app.pid) }
            if app.activationPolicy == .regular {
                dict[app.pid] = AppCacheEntry(app: app, windows: windows, isRegular: true)
            } else if app.activationPolicy == .accessory, !windows.isEmpty {
                dict[app.pid] = AppCacheEntry(app: app, windows: windows, isRegular: false)
            }
        }
        return (dict, busyPids)
    }

    nonisolated private static func canHaveSwitchableWindows(_ app: NSRunningApplication) -> Bool {
        switch app.activationPolicy {
        case .regular: return true
        // macOS 27 MenuBarAgent AX-lists its menu bar as an untitled AXDialog window.
        case .accessory: return app.bundleIdentifier != "com.apple.MenuBarAgent"
        default: return false
        }
    }

    private func installWorkspaceObservers() {
        let nc = NSWorkspace.shared.notificationCenter
        let perAppNames: [NSNotification.Name] = [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didDeactivateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ]
        for name in perAppNames {
            let isActivation = name == NSWorkspace.didActivateApplicationNotification
            let obs = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
                let pid = app.pid
                // An app that launched `.prohibited` (Chromium started by a PWA shim with
                // `--no-startup-window`) was skipped at launch; install once it activates.
                let needsObserver = isActivation && Self.canHaveSwitchableWindows(app)
                MainActor.assumeIsolated {
                    if needsObserver { self?.installAXObserver(forPid: pid) }
                    self?.scheduleBumpApp(pid: pid)
                }
            }
            observers.append(obs)
        }
        let terminateObs = nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.pid
            MainActor.assumeIsolated {
                guard let self else { return }
                self.uninstallAXObserver(forPid: pid)
                self.entries.removeValue(forKey: pid)
                // Stamp the removal so an in-flight scan that saw the app
                // alive can't resurrect its entry when it lands.
                self.scanGeneration += 1
                self.pidWriteGeneration[pid] = self.scanGeneration
                IconCache.evict(pid)
            }
        }
        observers.append(terminateObs)
        let launchObs = nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.pid
            let canHaveWindows = Self.canHaveSwitchableWindows(app)
            MainActor.assumeIsolated {
                if canHaveWindows {
                    self?.installAXObserver(forPid: pid)
                }
                self?.scheduleBumpApp(pid: pid)
            }
        }
        observers.append(launchObs)
        // A scan while the screen is locked reads no windows and caches every app as windowless (#250).
        unlockObserver = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.scheduleFullRefresh() }
        }
    }

    /// Install AX observers for every running app. The blocking AX calls
    /// (`AXObserverCreate` + 8× `AXObserverAddNotification`, each up to 0.2s
    /// when the target app is slow) run on a concurrent background queue so
    /// they never starve the main run loop. Without this, every hotkey event
    /// dispatched to main from the input thread had to wait behind the
    /// pending install backlog — turning the very first Cmd+Tab after launch
    /// into a 3–4s lag spike.
    private func installAXObserversForAllApps() {
        let pids = NSWorkspace.shared.runningApplications
            .filter(Self.canHaveSwitchableWindows)
            .map(\.pid)
        for pid in pids {
            installAXObserver(forPid: pid)
        }
    }

    private func installAXObserver(forPid pid: pid_t) {
        guard isRunning, axObservers[pid] == nil,
              axObserversInstalling[pid] == nil else { return }
        nextAXObserverInstallToken &+= 1
        let installToken = nextAXObserverInstallToken
        axObserversInstalling[pid] = installToken
        // Encode the refcon as a bit-pattern integer so it can cross the
        // sendable boundary without forcing an unchecked wrapper. The
        // pointer is stable for `self`'s lifetime and the observer callback
        // is always invoked while `self` is alive (uninstall stops it).
        let refconBits = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        axInstallQueue.async { [weak self] in
            guard let refcon = UnsafeMutableRawPointer(bitPattern: refconBits) else { return }
            let observer = Self.buildAXObserver(pid: pid, refcon: refcon)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isRunning else { return }
                // Termination/relaunch can invalidate this build while its AX
                // calls are blocked. Never clear or replace a newer pid install.
                guard self.axObserversInstalling[pid] == installToken else { return }
                self.axObserversInstalling.removeValue(forKey: pid)
                guard let observer else {
                    // App may not be AX-ready yet — workspace
                    // `didLaunchApplication` fires before AX server registers.
                    // Skip silently; next bumpApp through workspace events
                    // still keeps cache fresh.
                    self.axObserverFailures.insert(pid)
                    return
                }
                guard self.axObservers[pid] == nil else { return }
                // The app can terminate while the build was in flight on the
                // background queue — didTerminate's uninstall runs first and
                // finds nothing to remove. Installing anyway would retain the
                // observer + run-loop source for process lifetime and block a
                // future install if the OS recycles the pid. Dropping the
                // observer here is the cleanup: no source was added, and the
                // AX-server subscriptions died with the target process.
                guard let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else { return }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
                self.axObservers[pid] = observer
                self.axObserverFailures.remove(pid)
                self.scheduleBumpApp(pid: pid)
            }
        }
    }

    /// Pure AX-side work. Runs off-main so per-notification timeouts cannot
    /// stall the main run loop. The returned observer is not yet bound to
    /// any run loop — the caller hops to main to install the source.
    nonisolated private static func buildAXObserver(pid: pid_t, refcon: UnsafeMutableRawPointer) -> AXObserver? {
        var observer: AXObserver?
        let cb: AXObserverCallback = { _, element, notification, refcon in
            guard let refcon else { return }
            if CFEqual(notification, kAXWindowResizedNotification as CFString),
               !UserDefaults.standard.bool(forKey: "Switcher.adaptivePreviewWidth") { return }
            let cache = Unmanaged<AppCatalogCache>.fromOpaque(refcon).takeUnretainedValue()
            var elemPid: pid_t = 0
            AXUIElementGetPid(element, &elemPid)
            // A pure focus change reorders windows but never changes the window
            // *set* — route it to a cheap MRU nudge instead of a full per-pid
            // re-enumeration. Every set-changing notification (create/destroy/
            // miniaturize/hide/...) still triggers the full scan.
            let kind: AXNoteKind
            if CFEqual(notification, kAXFocusedWindowChangedNotification as CFString)
                || CFEqual(notification, kAXMainWindowChangedNotification as CFString) {
                // Both just reorder existing windows (a native-tab switch makes a
                // different window frontmost) — a cheap MRU nudge, not a re-scan.
                kind = .focus
            } else if CFEqual(notification, kAXWindowResizedNotification as CFString) {
                kind = .resize
            } else if CFEqual(notification, kAXTitleChangedNotification as CFString) {
                // Title churn is by far the loudest notification; while the panel
                // is hidden it changes nothing on screen, so only note the pid for
                // the next open and skip even a main-queue hop. (Read on the main
                // run loop, where this callback fires, so the flag is never torn.)
                axTitleChangedPids.withLock { [elemPid] in _ = $0.insert(elemPid) }
                if !axCatalogPanelVisible.withLock({ $0 }) { return }
                kind = .title
            } else {
                kind = .set
            }
            DispatchQueue.main.async {
                cache.handleAXNotification(pid: elemPid, kind: kind)
            }
        }
        let result = AXObserverCreate(pid, cb, &observer)
        guard result == .success, let observer else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        // Clamp per-call blocking when the target app is slow. Without this
        // `AXObserverAddNotification` can stall its thread indefinitely.
        AXUIElementSetMessagingTimeout(axApp, 0.2)
        var subscribed = 0
        for name in axNotifications where AXObserverAddNotification(observer, axApp, name as CFString, refcon) == .success {
            subscribed += 1
        }
        // Retry later rather than retaining an observer with no subscriptions.
        guard subscribed > 0 else { return nil }
        return observer
    }

    private func uninstallAXObserver(forPid pid: pid_t) {
        // Tearing down tracking for this pid (app terminated) — drop its coverage
        // memo too, before the observer guard so it clears even if no observer
        // was installed.
        pidCoverage.removeValue(forKey: pid)
        busyRescans.reset(pid)
        axObserverFailures.remove(pid)
        // Invalidate an off-main build even when no observer has attached yet.
        axObserversInstalling.removeValue(forKey: pid)
        guard let observer = axObservers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        // Removing AX-server registrations is synchronous IPC. Keep it off the
        // main actor (especially on termination, when the target is already gone)
        // and bound each call with a short timeout. The closure retains `observer`
        // until every registration has been removed.
        axInstallQueue.async {
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.2)
            for name in Self.axNotifications {
                _ = AXObserverRemoveNotification(observer, axApp, name as CFString)
            }
        }
    }

    /// Classification of an AX notification by its effect on the switcher.
    enum AXNoteKind {
        case focus  // reorders windows only
        case title  // changes a window's title only
        case set    // adds/removes/min/hides a window — needs a re-scan
        case resize // changes a window's size only, for adaptive preview widths
    }

    /// Set by `SwitcherController` to handle focus-change notifications without a
    /// window re-scan (a focus change only reorders existing windows). Receives
    /// the pid whose focused window changed.
    var onFocusChanged: ((pid_t) -> Void)?

    /// Set by `SwitcherController`: a window title changed while the panel is
    /// visible. Only fires when visible (titles don't matter when hidden), so the
    /// switcher can refresh displayed titles without paying any idle cost.
    var onVisibleTitleChanged: (() -> Void)?

    /// Dispatch an AX notification by kind: focus → cheap MRU nudge; title →
    /// notify the panel only while visible; everything else → full re-scan.
    func handleAXNotification(pid: pid_t, kind: AXNoteKind) {
        guard isRunning else { return }
        switch kind {
        case .focus:
            onFocusChanged?(pid)
        case .title:
            if panelVisible { onVisibleTitleChanged?() }
        case .set:
            scheduleBumpApp(pid: pid)
        case .resize:
            // A drag-resize posts a notification per frame; each re-scan copies the window list.
            resizeBumps[pid]?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.resizeBumps[pid] = nil
                self?.scheduleBumpApp(pid: pid)
            }
            resizeBumps[pid] = item
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
        }
    }

    /// Coalesces bump requests — an app-switch (deactivate + activate), an AX
    /// notification storm (bursts of window create/destroy), and workspace
    /// hide/unhide/launch events that all land in the same run-loop tick fold
    /// into a single `bumpApps` call. That call takes exactly one shared
    /// `CGWindowListCopyWindowInfo` snapshot for the whole batch instead of one
    /// per pid, so a 5-app storm costs one full-system window-list copy, not 5.
    private func scheduleBumpApp(pid: pid_t) {
        guard isRunning else { return }
        let wasEmpty = pendingBumps.isEmpty
        pendingBumps.insert(pid)
        if wasEmpty {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let toBump = self.pendingBumps
                self.pendingBumps.removeAll()
                self.bumpApps(pids: toBump)
            }
        }
    }

    /// A busy app posts no notification when it catches up, so without this its
    /// entry would keep the stale scan until the user switched to it.
    private func noteScan(pid: pid_t, isBusy: Bool) {
        guard isBusy else { return busyRescans.reset(pid) }
        guard let delay = busyRescans.next(pid) else { return }
        let lifecycle = lifecycleGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning, lifecycle == self.lifecycleGeneration,
                  self.busyRescans.fire(pid) else { return }
            self.scheduleBumpApp(pid: pid)
        }
    }

    /// Refresh the cached window inventory for a set of pids off one shared CG
    /// snapshot. Self is no longer force-removed: as an accessory app it only
    /// earns a cache entry when it has a window (the Settings window). Showing/
    /// hiding the borderless switcher panel yields no standard window, so a
    /// self bump just clears the entry again.
    func bumpApps(pids: Set<pid_t>) {
        guard isRunning, !pids.isEmpty else { return }
        scanGeneration += 1
        let gen = scanGeneration
        let lifecycle = lifecycleGeneration
        // Resolve policy and reserve in-flight slots on main. Pids already in
        // flight collapse into the pending set and re-run when the current scan
        // lands. Value-type `plan` crosses to the snapshot queue; the
        // `apps`/`accessoryPids` lookups stay main-only (read in the completion).
        // Each plan item carries the pid's prior coverage memo so the off-main
        // pass can decide (against the fresh CG hint) whether the brute scan can
        // be skipped — read here on main, where `pidCoverage` lives.
        var plan: [(pid: pid_t, isRegular: Bool, previous: [WindowInfo], priorCoverage: (expected: Set<CGWindowID>, uncoverable: Set<CGWindowID>)?)] = []
        plan.reserveCapacity(pids.count)
        var apps: [pid_t: NSRunningApplication] = [:]
        var accessoryPids = Set<pid_t>()
        for pid in pids {
            if pidBumpInFlight.contains(pid) {
                pidBumpPending.insert(pid)
                continue
            }
            // Direct pid lookup instead of scanning the whole running-app list;
            // `NSRunningApplication(processIdentifier:)` is O(1) and always
            // reflects the current process table.
            guard let app = NSRunningApplication(processIdentifier: pid) else {
                entries.removeValue(forKey: pid)
                pidCoverage.removeValue(forKey: pid)
                pidWriteGeneration[pid] = gen
                continue
            }
            let policy = app.activationPolicy
            guard Self.canHaveSwitchableWindows(app) else {
                entries.removeValue(forKey: pid)
                pidCoverage.removeValue(forKey: pid)
                pidWriteGeneration[pid] = gen
                continue
            }
            pidBumpInFlight.insert(pid)
            apps[pid] = app
            if policy == .accessory { accessoryPids.insert(pid) }
            plan.append((pid, policy == .regular, entries[pid]?.windows ?? [], pidCoverage[pid]))
        }
        guard !plan.isEmpty else { return }

        let planSnapshot = plan
        let appsSnapshot = apps
        let accessorySnapshot = accessoryPids
        snapshotQueue.async { [weak self] in
            let cgSnapshot = WindowEnumerator.snapshotCGWindowMap()
            let count = planSnapshot.count
            // Reuse the memoized uncoverable wids only while the CG hint is
            // unchanged from the bump that produced them; any hint change (a real
            // window opened/closed) drops back to a full sweep that re-memoizes.
            @Sendable func scan(_ item: (pid: pid_t, isRegular: Bool, previous: [WindowInfo], priorCoverage: (expected: Set<CGWindowID>, uncoverable: Set<CGWindowID>)?)) -> BumpScan {
                let expected = cgSnapshot.ids(for: item.pid)
                let known = (item.priorCoverage?.expected == expected) ? (item.priorCoverage?.uncoverable ?? []) : []
                let result = WindowEnumerator.enumerate(
                    forPid: item.pid,
                    isRegularApp: item.isRegular,
                    expectedCGWindowIDs: expected,
                    cgZOrder: cgSnapshot.zOrder(for: item.pid),
                    knownUncoverable: known,
                    nonNormalLayerWids: cgSnapshot.nonNormalLayer(for: item.pid),
                    onscreenWids: cgSnapshot.onscreen(for: item.pid),
                    previous: item.previous
                )
                return BumpScan(windows: result.windows, expected: expected, uncoverable: result.uncoverable, isBusy: result.isBusy)
            }
            var scanBuffer = [BumpScan](repeating: BumpScan(), count: count)
            if count == 1 {
                scanBuffer[0] = scan(planSnapshot[0])
            } else {
                // Parallelize the per-pid AX scans (each blocks on AX timeouts)
                // while still sharing the single CG snapshot above.
                scanBuffer.withUnsafeMutableBufferPointer { buffer in
                    let output = DisjointWriteBuffer(buffer)
                    DispatchQueue.concurrentPerform(iterations: count) { index in
                        output.set(scan(planSnapshot[index]), at: index)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self, self.isRunning,
                      lifecycle == self.lifecycleGeneration else { return }
                var rebump = Set<pid_t>()
                for index in 0..<count {
                    let pid = planSnapshot[index].pid
                    let scan = scanBuffer[index]
                    self.pidBumpInFlight.remove(pid)
                    self.noteScan(pid: pid, isBusy: scan.isBusy)
                    if let app = appsSnapshot[pid], (self.pidWriteGeneration[pid] ?? 0) <= gen {
                        self.pidWriteGeneration[pid] = gen
                        if planSnapshot[index].isRegular {
                            self.entries[pid] = AppCacheEntry(app: app, windows: scan.windows, isRegular: true)
                            self.pidCoverage[pid] = (scan.expected, scan.uncoverable)
                        } else if accessorySnapshot.contains(pid), !scan.windows.isEmpty {
                            self.entries[pid] = AppCacheEntry(app: app, windows: scan.windows, isRegular: false)
                            self.pidCoverage[pid] = (scan.expected, scan.uncoverable)
                        } else {
                            self.entries.removeValue(forKey: pid)
                            self.pidCoverage.removeValue(forKey: pid)
                        }
                    }
                    // Re-bump if another request landed while in flight —
                    // captures AX state that changed between scan and
                    // completion (typical during rapid window-creation bursts).
                    if self.pidBumpPending.remove(pid) != nil {
                        rebump.insert(pid)
                    }
                }
                if !rebump.isEmpty {
                    self.bumpApps(pids: rebump)
                }
            }
        }
    }

    nonisolated deinit {
        tearDownOnMainActor {
            let nc = NSWorkspace.shared.notificationCenter
            for observer in observers { nc.removeObserver(observer) }
            if let unlockObserver { DistributedNotificationCenter.default().removeObserver(unlockObserver) }
            for (_, observer) in axObservers {
                CFRunLoopRemoveSource(
                    CFRunLoopGetMain(),
                    AXObserverGetRunLoopSource(observer),
                    .defaultMode
                )
            }
        }
    }
}
