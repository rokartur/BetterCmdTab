import AppKit
import CoreGraphics
import os

/// Applies the user's catalog-filter preferences (per-app hide rules, pinned
/// apps, minimized/hidden visibility) to produced switcher rows and app lists.
///
/// `config()` is `nonisolated` and reads `UserDefaults` directly: the cold
/// catalog paths (`AppCatalog.snapshot`, `AppCatalogCache.computeEntries`) run
/// off the main actor, where the `@MainActor` `Preferences` singleton can't be
/// touched. `UserDefaults` reads are thread-safe and the keys are shared with
/// `Preferences.Keys` so the two never drift.
enum CatalogFilter {
    struct Config: Sendable {
        /// Per-app hide override, keyed by bundle ID. Only entries that actually
        /// hide something are stored — a `.dontHide` exception is neutral and
        /// omitted, so an absent key means "apply the global toggles".
        let hideModes: [String: HideWindowsMode]
        /// Pre-folded, non-empty title fragments keyed by bundle ID. Empty for
        /// the common case, keeping the row-filter hot path allocation-free.
        let excludedTitleFragments: [String: [String]]
        let pinned: [String]
        let showMinimized: Bool
        let showHidden: Bool
        let showWindowless: Bool
        let spaceScope: SpaceScope
        let sortOrder: SwitcherSortOrder
        /// Sink hidden apps to the end via `statusPriority` bucketing (not
        /// `filteredRows`; `showHidden` still governs whether they appear).
        /// Not per-shortcut overridable, so `overlay` passes it through.
        let sinkHiddenApps: Bool

        /// Sink minimized windows into their own bucket via `statusPriority`
        /// (not `filteredRows`; `showMinimized` still governs whether they
        /// appear). Independent of `sinkHiddenApps` since #159.
        /// Not per-shortcut overridable, so `overlay` passes it through.
        let sinkMinimizedWindows: Bool

        /// The frontmost app when the shortcut excludes it (#190), set per trigger. `filteredRows`
        /// drops its rows; `filteredApps` keeps it and the switcher drops it from the primed list.
        var excludedPid: pid_t?
        /// `excludedPid`'s bundle, kept from the trigger: a pid lookup misses apps whose launcher execs (#209).
        var excludedBundleID: String?

        /// No preference filtering and no reordering, so the filters skip that
        /// work. `filteredRows` still drops `excludedPid`.
        var isIdentity: Bool {
            hideModes.isEmpty && pinned.isEmpty && showMinimized && showHidden && showWindowless && spaceScope == .allSpaces && sortOrder == .mru
        }
    }

    nonisolated static func config() -> Config {
        let defaults = UserDefaults.standard
        var hideModes: [String: HideWindowsMode] = [:]
        if let raw = defaults.array(forKey: Preferences.Keys.appExceptions) as? [[String: String]] {
            for entry in raw {
                guard let bid = entry["bundleID"], !bid.isEmpty else { continue }
                let mode = entry["hide"].flatMap(HideWindowsMode.init) ?? .dontHide
                if mode != .dontHide { hideModes[bid] = mode }
            }
        }
        var excludedTitleFragments: [String: [String]] = [:]
        let rawExclusions = (defaults.dictionary(forKey: Preferences.Keys.windowTitleExclusions) ?? [:]).compactMapValues { $0 as? [String] }
        for (bid, fragments) in rawExclusions {
            let folded = cleanedTitleFragments(fragments)
                .map { $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
            if !folded.isEmpty { excludedTitleFragments[bid] = folded }
        }
        let sortRaw = defaults.string(forKey: Preferences.Keys.sortOrder)
        return Config(
            hideModes: hideModes,
            excludedTitleFragments: excludedTitleFragments,
            pinned: defaults.stringArray(forKey: Preferences.Keys.pinnedBundleIDs) ?? [],
            showMinimized: defaults.object(forKey: Preferences.Keys.showMinimizedWindows) as? Bool ?? true,
            showHidden: defaults.object(forKey: Preferences.Keys.showHiddenApps) as? Bool ?? true,
            showWindowless: defaults.object(forKey: Preferences.Keys.showWindowlessApps) as? Bool ?? true,
            spaceScope: Preferences.storedSpaceScope(defaults),
            sortOrder: sortRaw.flatMap(SwitcherSortOrder.init(rawValue:)) ?? .mru,
            sinkHiddenApps: defaults.object(forKey: Preferences.Keys.sinkHiddenApps) as? Bool ?? true,
            sinkMinimizedWindows: defaults.object(forKey: Preferences.Keys.sinkMinimizedWindows) as? Bool ?? true
        )
    }

    /// Overlay a per-shortcut override (#74) onto a base config, substituting only
    /// the fields the override actually sets. Pure and `Sendable`-safe — the
    /// resolved `Config` is built once on the main actor when a trigger fires and
    /// threaded into the off-main catalog filter, so a shortcut can widen/narrow
    /// the row set (e.g. force "all Spaces") without touching `UserDefaults`.
    static func overlay(_ base: Config, _ ov: ShortcutOverride) -> Config {
        Config(
            hideModes: base.hideModes,
            excludedTitleFragments: base.excludedTitleFragments,
            pinned: base.pinned,
            showMinimized: ov.showMinimized ?? base.showMinimized,
            showHidden: ov.showHidden ?? base.showHidden,
            showWindowless: ov.showWindowless ?? base.showWindowless,
            spaceScope: ov.spaceScope.resolvedScope ?? base.spaceScope,
            sortOrder: ov.sortOrder ?? base.sortOrder,
            sinkHiddenApps: base.sinkHiddenApps,
            sinkMinimizedWindows: base.sinkMinimizedWindows
        )
    }

    /// Drop the excluded app's rows (#190), apps hidden by their exception and
    /// (optionally) minimized/hidden windows, then move pinned apps to the front in
    /// pin order. Other placeholders (cache-warm rows) are never filtered or reordered.
    static func filteredRows(_ rows: [SwitcherRow], _ cfg: Config) -> [SwitcherRow] {
        var rows = rows
        if let pid = cfg.excludedPid { rows.removeAll { $0.pid == pid } }
        // Resolve Space membership once and share it across both Space-based
        // filters so a reveal never queries the same window's Space twice. A
        // narrowing Space scope needs every window's Space; the phantom filter
        // only cares about off-screen windows, so under the all-Spaces scope we
        // resolve just those (see resolveSpaces).
        //
        // Gate the whole thing behind a pure, IPC-free precheck: a phantom can
        // only be dropped when some app has two or more window-bearing rows (the
        // never-shown helper always coexists with the app's real window — see
        // phantomWindowOffsets). When that's impossible and the scope is all
        // Spaces, skip resolveSpaces entirely so a default-config reveal pays
        // zero WindowServer round-trips on the ⌘Tab hot path.
        let spaces = needsSpaceResolution(rows, cfg)
            ? resolveSpacesMemoized(rows, scope: cfg.spaceScope)
            : .unavailable

        // Drop Electron-style phantom windows, unconditionally. These are
        // never-shown helper windows the user can't reach (not a preference), so
        // they're removed even under an identity config that skips the rest.
        let phantomFiltered = filterPhantomWindows(rows, spaces)
        let titleFiltered = filterExcludedWindowTitles(phantomFiltered, cfg.excludedTitleFragments)
        if cfg.isIdentity { return titleFiltered }
        // Flags rather than a filter: a rescued row has to slot back in at its
        // original index so MRU order survives. Only reached on a non-identity
        // config — the default reveal returned above.
        var kept = titleFiltered.map {
            includes(bundleID: $0.bundleIdentifier, isPlaceholder: $0.isPlaceholder, isMinimized: $0.isMinimized, appHidden: $0.isHidden, hasWindow: $0.window != nil, cfg)
        }
        // An app with every row dropped as minimized is unreachable, since only
        // activating it un-minimizes it (#168).
        if cfg.showWindowless, !cfg.showMinimized {
            for index in strandedAppIndices(
                pids: titleFiltered.map(\.pid),
                kept: kept,
                rescuable: titleFiltered.map {
                    isRescuable(bundleID: $0.bundleIdentifier, appHidden: $0.isHidden, hasWindow: $0.window != nil, cfg)
                }
            ) {
                kept[index] = true
            }
        }
        var filtered = titleFiltered.indices.compactMap { kept[$0] ? titleFiltered[$0] : nil }
        if cfg.sortOrder != .mru {
            filtered = applySortOrder(filtered, cfg.sortOrder, name: { $0.appName }, bundleID: { $0.bundleIdentifier }, pid: { $0.pid })
        }
        filtered = pinnedToFront(filtered, cfg.pinned)
        if cfg.spaceScope != .allSpaces {
            filtered = filterToAllowedSpaces(filtered, spaces)
        }
        return filtered
    }

    /// Apply app-scoped, case/diacritic-insensitive title exclusions. The
    /// dictionary is empty for users without rules, so the common path returns
    /// the original array without inspecting or folding any title. An app whose
    /// every window matches keeps one windowless row, as if it had no windows.
    static func filterExcludedWindowTitles(
        _ rows: [SwitcherRow],
        _ fragmentsByBundleID: [String: [String]]
    ) -> [SwitcherRow] {
        guard !fragmentsByBundleID.isEmpty else { return rows }
        let excluded = rows.map { isExcludedByTitle($0, fragmentsByBundleID) }
        var appsWithARow = Set<pid_t>()
        for (row, isExcluded) in zip(rows, excluded) where !isExcluded {
            if let pid = row.pid { appsWithARow.insert(pid) }
        }
        var result: [SwitcherRow] = []
        result.reserveCapacity(rows.count)
        for (row, isExcluded) in zip(rows, excluded) {
            guard isExcluded else {
                result.append(row)
                continue
            }
            // Same rule as AppCatalogCache's windowless rows: regular apps only.
            guard let app = row.app, app.activationPolicy == .regular,
                  appsWithARow.insert(app.pid).inserted else { continue }
            result.append(SwitcherRow(app: app, window: nil, windowTitle: "", isMinimized: false))
        }
        return result
    }

    private static func isExcludedByTitle(_ row: SwitcherRow, _ fragmentsByBundleID: [String: [String]]) -> Bool {
        guard row.window != nil,
              !row.windowTitle.isEmpty,
              let bundleID = row.bundleIdentifier,
              let fragments = fragmentsByBundleID[bundleID] else { return false }
        let title = row.windowTitle.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        return fragments.contains { title.contains($0) }
    }

    /// Trim, drop empty fragments, and dedupe case-insensitively, keeping the
    /// user's order so settings and config.json round-trip unchanged.
    static func cleanedTitleFragments(_ fragments: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for fragment in fragments {
            let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let key = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            if seen.insert(key).inserted { result.append(trimmed) }
        }
        return result
    }

    /// Whether this reveal needs any WindowServer Space resolution. A narrowing
    /// Space scope always does; otherwise it's needed only when a
    /// phantom could exist — i.e. some app has two or more window-bearing rows,
    /// since `phantomWindowOffsets` can never drop an app's lone window. Pure and
    /// IPC-free, so the common "nothing to drop" reveal skips `resolveSpaces`.
    static func needsSpaceResolution(_ rows: [SwitcherRow], _ cfg: Config) -> Bool {
        cfg.spaceScope != .allSpaces || hasMultiWindowApp(pids: rows.map { $0.cgWindowID != 0 ? $0.pid : nil })
    }

    /// Pure core of `needsSpaceResolution`: true when any pid appears on two or
    /// more window-bearing rows. `nil` entries (windowless / launchable / recent
    /// rows) are ignored. Split out so the gate can be unit-tested without
    /// constructing `SwitcherRow`s.
    static func hasMultiWindowApp(pids: [pid_t?]) -> Bool {
        var seen = Set<pid_t>()
        for case let pid? in pids where !seen.insert(pid).inserted { return true }
        return false
    }

    /// Collapse a window-level row list to one row per application (classic
    /// ⌘Tab). Each app lands at the position of its first row — its place in the
    /// MRU order — and, when `preferVisible` is set, is represented by its first
    /// *non-minimized* window so selecting the row activates the app on a visible
    /// window. Rows without a pid (launchables, recently-closed) and placeholders
    /// pass through untouched, so search/launcher results and cache-warm rows are
    /// unaffected.
    ///
    /// Applied by `SwitcherController` on the app-switch reveal paths only — not
    /// inside `filteredRows`, so the cache stays a canonical per-window list that
    /// the windows-only (⌘`) and current-app-windows scope paths can still read in
    /// full.
    ///
    /// `onlyBundleIDs` collapses just those apps (#253); every other app keeps a row per
    /// window. nil collapses every app.
    static func collapseToApplications(_ rows: [SwitcherRow], onlyBundleIDs: Set<String>? = nil, preferVisible: Bool) -> [SwitcherRow] {
        keptApplicationIndices(pids: collapsiblePids(rows.map { ($0.pid, $0.bundleIdentifier) }, onlyBundleIDs: onlyBundleIDs),
                               placeholders: rows.map(\.isPlaceholder),
                               minimized: rows.map(\.isMinimized),
                               preferVisible: preferVisible)
            .map { rows[$0] }
    }

    /// A nil pid passes through `keptApplicationIndices` untouched, so blanking the pid of an
    /// app outside `onlyBundleIDs` keeps each of its windows as its own row.
    static func collapsiblePids(_ apps: [(pid: pid_t?, bundleID: String?)], onlyBundleIDs: Set<String>?) -> [pid_t?] {
        guard let onlyBundleIDs else { return apps.map(\.pid) }
        return apps.map { app in app.bundleID.map(onlyBundleIDs.contains) == true ? app.pid : nil }
    }

    /// Pure index-level core of `collapseToApplications`, split out so it can be
    /// unit-tested without constructing `NSRunningApplication`s. Returns one index
    /// per process id — at the slot of that pid's first row — plus every index
    /// whose pid is nil (launchables / recently-closed) or that is a placeholder.
    ///
    /// `preferVisible` moves that index on to the app's first non-minimized
    /// window, keeping the slot. It carries `sinkMinimizedWindows`, because the
    /// two are the same question: a collapsed row means "the app", not "this
    /// window", and `Activator` un-minimizes whatever it is handed, so while the
    /// user sinks minimized windows, electing one would restore a window they
    /// deliberately put away. With sinking off they asked for pure recency
    /// instead (#159) — the most recent window then represents the app even when
    /// it is minimized, which is the entire point of the preference.
    ///
    /// While it is on the upgrade is never redundant: a same-pid run can straddle
    /// the bucket boundary (one app owning the last bucket-0 row and the first
    /// bucket-1 row), and under `.alphabetical` / `.launchOrder` the name/pid sort
    /// makes an app's rows contiguous across buckets outright — either way per-app
    /// window recency can put a just-minimized window at the head of the run.
    static func keptApplicationIndices(pids: [pid_t?], placeholders: [Bool], minimized: [Bool],
                                       preferVisible: Bool) -> [Int] {
        var slotByPid: [pid_t: Int] = [:]
        var kept: [Int] = []
        kept.reserveCapacity(pids.count)
        func isMinimized(_ index: Int) -> Bool { index < minimized.count && minimized[index] }
        for index in pids.indices {
            let isPlaceholder = index < placeholders.count && placeholders[index]
            if isPlaceholder {
                kept.append(index)                       // cache-warm rows pass through
            } else if let pid = pids[index] {
                guard let slot = slotByPid[pid] else {
                    slotByPid[pid] = kept.count           // first window of the app
                    kept.append(index)
                    continue
                }
                // Upgrade the app's representative to a visible window, keeping
                // its slot; all-minimized apps keep the first row as elected.
                if preferVisible, !isMinimized(index), isMinimized(kept[slot]) { kept[slot] = index }
            } else {
                kept.append(index)                       // no pid (launchable / recently-closed)
            }
        }
        return kept
    }

    /// Space membership resolved once per `filteredRows` call and shared by the
    /// phantom filter and the Space-scope filter, so neither re-queries
    /// WindowServer for the same window. `spaceByWindow` maps each *resolved*
    /// window id to its single Space; `confirmedSpaceless` is the set of wids
    /// WindowServer positively reports as belonging to no Space (the phantom
    /// signal — never multi-Space/sticky or failed queries); `onScreen` is the
    /// set of currently visible window ids; `allowedSpaces` is the set the
    /// scope filter keeps (the focused Space, or every display's visible Space
    /// — see `resolveSpaces`), and is empty when the private Space API is
    /// unavailable, in which case both filters no-op.
    struct SpaceResolution {
        let spaceByWindow: [CGWindowID: UInt64]
        let confirmedSpaceless: Set<CGWindowID>
        let onScreen: Set<CGWindowID>
        let allowedSpaces: Set<UInt64>

        /// Space API unavailable — callers degrade to showing every window.
        static let unavailable = SpaceResolution(spaceByWindow: [:], confirmedSpaceless: [], onScreen: [], allowedSpaces: [])
    }

    /// Resolve Space membership for `rows` under `scope`. A narrowing scope
    /// (current/visible Spaces) queries every window; under `.allSpaces` only
    /// off-screen windows are — an on-screen window is by definition on a Space,
    /// so the phantom filter doesn't need it and we skip that per-window IPC.
    ///
    /// `allowedSpaces` is the focused Space for `.currentSpace` (and
    /// `.allSpaces`, where it only marks API availability), plus each display's
    /// visible Space for `.visibleSpaces` (#57). The focused Space is always
    /// included, so the visible-Spaces filter can never hide the Space the user
    /// is looking at even if the display-spaces query comes back partial.
    /// One ⌘Tab chord calls `filteredRows` several times within ~100 ms (the
    /// primed prefetch, the reveal, the refresh apply, the fast-tap commit),
    /// and every Space resolution is synchronous WindowServer IPC on the main
    /// thread (`CGWindowListCopyWindowInfo` + per-wid `CGSCopySpacesForWindows`).
    /// Memoize the last resolution briefly so one chord pays for it once.
    ///
    /// Reuse is exact w.r.t. the window population: a hit requires the same
    /// scope and every requested wid already covered by the memoized call, so
    /// a window created between calls forces a fresh resolution. What can go
    /// stale inside the TTL is WindowServer-side state (active Space,
    /// on-screen set) — bounded at 100 ms and self-correcting on the next
    /// resolve, and no worse in kind than the pre-memo behavior of applying a
    /// resolution computed milliseconds earlier to a reveal.
    private struct SpaceMemo {
        let scope: SpaceScope
        let wids: Set<CGWindowID>
        let at: TimeInterval
        let res: SpaceResolution
    }
    private static let spaceMemo = OSAllocatedUnfairLock<SpaceMemo?>(initialState: nil)
    static let spaceMemoTTL: TimeInterval = 0.1

    /// Drop the memoized Space resolution so the next `resolveSpacesMemoized`
    /// recomputes against live WindowServer state. Called when the active Space
    /// flips: the memo's `allowedSpaces` was resolved for the *previous* active
    /// Space, so a reveal within the 100 ms TTL right after a Space switch could
    /// otherwise filter a `.currentSpace`/`.visibleSpaces` scope against the old
    /// Space and hide every window (empty panel). One unfair-lock write — cheap.
    static func invalidateSpaceMemo() {
        spaceMemo.withLock { $0 = nil }
    }

    /// Pure reuse decision for the Space-resolution memo, split out so it can
    /// be unit-tested without WindowServer.
    static func spaceMemoValid(
        scope: SpaceScope, candidates: Set<CGWindowID>,
        memoScope: SpaceScope, memoWids: Set<CGWindowID>, age: TimeInterval
    ) -> Bool {
        scope == memoScope && age >= 0 && age < spaceMemoTTL && candidates.isSubset(of: memoWids)
    }

    static func resolveSpacesMemoized(_ rows: [SwitcherRow], scope: SpaceScope) -> SpaceResolution {
        // Keyboard focus can cross displays without a Space-change notification (#337).
        let current = scope == .currentSpace ? currentDisplaySpace() : nil
        let candidates = Set(rows.lazy.map(\.cgWindowID).filter { $0 != 0 })
        let now = ProcessInfo.processInfo.systemUptime
        let hit = spaceMemo.withLock { memo -> SpaceResolution? in
            guard let cached = memo,
                  scope != .currentSpace || current.map(cached.res.allowedSpaces.contains) == true,
                  spaceMemoValid(scope: scope, candidates: candidates,
                                 memoScope: cached.scope, memoWids: cached.wids, age: now - cached.at)
            else { return nil }
            return cached.res
        }
        if let hit { return hit }
        let res = resolveSpaces(rows, scope: scope, current: current)
        spaceMemo.withLock { $0 = SpaceMemo(scope: scope, wids: candidates, at: now, res: res) }
        return res
    }

    private static func currentDisplaySpace() -> UInt64? {
        let mode = UserDefaults.standard.string(forKey: Preferences.Keys.switcherDisplayMode)
            .flatMap(SwitcherDisplayMode.init(rawValue:)) ?? .mouseCursor
        return displaySpace(mode, cursor: PrivateAPI.spaceUnderCursor(), menuBar: PrivateAPI.menuBarSpace())
            ?? PrivateAPI.activeSpace()
    }

    static func displaySpace(_ mode: SwitcherDisplayMode, cursor: @autoclosure () -> UInt64?,
                             menuBar: @autoclosure () -> UInt64?) -> UInt64? {
        switch mode {
        case .mouseCursor: return cursor()
        case .activeWindow, .allDisplays: return menuBar()
        case .mainDisplay: return nil
        }
    }

    private static func resolveSpaces(_ rows: [SwitcherRow], scope: SpaceScope, current: UInt64?) -> SpaceResolution {
        guard let active = scope == .currentSpace ? current : PrivateAPI.activeSpace() else { return .unavailable }
        var allowed: Set<UInt64> = [active]
        if scope == .visibleSpaces {
            allowed.formUnion(PrivateAPI.visibleSpaces())
        }
        let needsAllWindows = scope != .allSpaces
        let onScreen = onScreenWindowIDs()
        // Unique wids to resolve (browser-tab rows can share a parent wid).
        var wids = Set<CGWindowID>()
        for row in rows where row.cgWindowID != 0 {
            if needsAllWindows || !onScreen.contains(row.cgWindowID) {
                wids.insert(row.cgWindowID)
            }
        }
        let membership = wids.isEmpty
            ? (resolved: [CGWindowID: UInt64](), spaceless: Set<CGWindowID>())
            : PrivateAPI.spaceMembership(forWindows: Array(wids))
        return SpaceResolution(
            spaceByWindow: membership.resolved,
            confirmedSpaceless: membership.spaceless,
            onScreen: onScreen,
            allowedSpaces: allowed
        )
    }

    /// Convenience for standalone callers outside the `filteredRows` pipeline
    /// (e.g. the windows-only scope path) that don't already hold a shared
    /// `SpaceResolution`. Resolves every window's Space, then filters to the
    /// focused Space only.
    static func filterToCurrentSpace(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        filterToAllowedSpaces(rows, resolveSpacesMemoized(rows, scope: .currentSpace))
    }

    /// Drop windows that live on a Space outside `allowedSpaces`, plus
    /// confirmed-spaceless windows of an app that has a window on some Space:
    /// that is the shape of a tabbed-away native tab (TextEdit, Preview), and
    /// activating one drags it onto the current Space. Kept: rows without a real
    /// window, multi-Space (sticky) or unresolved windows, minimized windows,
    /// expanded-tab rows (the user asked for them), an app whose only windows
    /// are spaceless, and every spaceless window under Stage Manager, which
    /// parks off-stage windows spaceless (#116). The All Spaces scope skips this
    /// filter; there `resolveTabStacks` folds such a tab under the front that
    /// resolves to a Space (#301). Degrades to a no-op without `SpaceResolution`.
    static func filterToAllowedSpaces(
        _ rows: [SwitcherRow],
        _ spaces: SpaceResolution,
        stageManager: Bool = WindowEnumerator.isStageManagerEnabled
    ) -> [SwitcherRow] {
        guard !spaces.allowedSpaces.isEmpty, !spaces.spaceByWindow.isEmpty else { return rows }
        let dropsSpaceless = !stageManager && !spaces.confirmedSpaceless.isEmpty
        let pidsOnASpace = dropsSpaceless ? pidsWithWindowOnASpace(rows, spaces) : []
        var dropOffsets = Set<Int>()
        for (offset, row) in rows.enumerated() where row.cgWindowID != 0 {
            if let space = spaces.spaceByWindow[row.cgWindowID], !spaces.allowedSpaces.contains(space) {
                dropOffsets.insert(offset)
            } else if dropsSpaceless, spaces.confirmedSpaceless.contains(row.cgWindowID),
                      !row.isMinimized, !row.isTabSibling,
                      let pid = row.pid, pidsOnASpace.contains(pid) {
                dropOffsets.insert(offset)
            }
        }
        if dropOffsets.isEmpty { return rows }
        return rows.enumerated().filter { !dropOffsets.contains($0.offset) }.map(\.element)
    }

    private static func pidsWithWindowOnASpace(_ rows: [SwitcherRow], _ spaces: SpaceResolution) -> Set<pid_t> {
        var pids = Set<pid_t>()
        for row in rows where spaces.spaceByWindow[row.cgWindowID] != nil {
            if let pid = row.pid { pids.insert(pid) }
        }
        return pids
    }

    struct PhantomWindowCandidate {
        let offset: Int
        let pid: pid_t
        let wid: CGWindowID
        let onScreen: Bool
        let isMinimized: Bool
        let isTabSibling: Bool
        let hasPhantomTitle: Bool
    }

    // Grok Bot keeps three titled overlays below the Dock level. Only read
    // the bundle ID for those titles, and still require the usual Space checks.
    static func isPhantomTitle(_ title: String, bundleID: @autoclosure () -> String?) -> Bool {
        if title.isEmpty { return true }
        guard title == "Sand" || title == "Grok Bot Point and Chat" else { return false }
        return bundleID() == "com.anysphere.sand"
    }

    /// Drop "phantom" windows: real CGWindow-backed rows that WindowServer
    /// reports as belonging to no Space at all. Electron apps (Teams, Signal, …)
    /// keep a hidden `BrowserWindow` that the AX window list still reports — it
    /// has a valid CGWindowID and standard subrole but a blank title, so it
    /// surfaces as a duplicate row labelled with the bare app name. A never-shown
    /// window belongs to no Space; minimized, hidden-app, other-Space, sticky
    /// (All Desktops) and fullscreen windows all keep theirs.
    ///
    /// Four guards keep the failure bias on the safe side — drop only what we're
    /// sure is unreachable, never the user's actual window:
    ///   1. Only a window WindowServer *positively* reports as spaceless
    ///      (`confirmedSpaceless`, `count == 0`) is a candidate. A multi-Space /
    ///      sticky window or a failed Space query is not spaceless, so it's kept.
    ///      On-screen windows are never queried, which also bounds the per-window
    ///      `CGSCopySpacesForWindows` IPCs to off-screen rows.
    ///   2. Minimized windows are never candidates — a minimized window is a real
    ///      user window (the Electron phantom is never minimized). Background
    ///      tabs surfaced as their own rows ("expand tabs as windows",
    ///      `isTabSibling`) are never candidates either: a tabbed-away window is
    ///      spaceless exactly like the Electron helper, but the user asked for it.
    ///   3. Stage Manager can make real windows spaceless. Keep titled
    ///      windows except for Grok Bot's known overlay titles.
    ///   4. A spaceless window is dropped only when its app *also* has a window
    ///      that occupies a Space (on-screen, or a sibling that resolved). A
    ///      phantom always coexists with the app's real window, so this still
    ///      catches it — but if an app's *only* window is spaceless, it's kept
    ///      rather than vanishing from the switcher.
    ///
    /// Reads Space membership from the shared `SpaceResolution`; degrades to a
    /// no-op when it's unavailable.
    static func filterPhantomWindows(_ rows: [SwitcherRow], _ spaces: SpaceResolution) -> [SwitcherRow] {
        guard !spaces.allowedSpaces.isEmpty else { return rows }

        // Every window-bearing row tagged with whether WindowServer currently
        // shows it and whether it's minimized. The wid is the one captured at
        // enumeration time (no AX round-trip). Rows without a real window
        // (placeholders/launchables/recents) carry wid 0 or no pid and are never
        // candidates.
        let windowRows = rows.enumerated().compactMap { index, row -> PhantomWindowCandidate? in
            guard row.cgWindowID != 0, let pid = row.pid else { return nil }
            return PhantomWindowCandidate(
                offset: index,
                pid: pid,
                wid: row.cgWindowID,
                onScreen: spaces.onScreen.contains(row.cgWindowID),
                isMinimized: row.isMinimized,
                isTabSibling: row.isTabSibling,
                hasPhantomTitle: isPhantomTitle(row.windowTitle, bundleID: row.bundleIdentifier)
            )
        }
        let dropOffsets = phantomWindowOffsets(
            windowRows: windowRows,
            resolvedCandidateWids: Set(spaces.spaceByWindow.keys),
            spacelessWids: spaces.confirmedSpaceless
        )
        if dropOffsets.isEmpty { return rows }
        return rows.enumerated().filter { !dropOffsets.contains($0.offset) }.map(\.element)
    }

    /// Pure index-level core of `filterPhantomWindows`, split out so it can be
    /// unit-tested without CGS calls or `SwitcherRow`/AX. `windowRows` is every
    /// window-bearing row (offset, owning pid, wid, on-screen flag, minimized
    /// flag, tab-sibling flag, phantom title match); `resolvedCandidateWids` is the
    /// set of wids that resolved to a Space; `spacelessWids` is the set
    /// WindowServer positively reports as belonging to no Space. Returns the
    /// offsets to drop: helper-titled, non-minimized, non-tab, confirmed-spaceless
    /// windows whose app also has a window occupying a Space (so a real window
    /// exists and this one is the never-shown helper).
    static func phantomWindowOffsets(
        windowRows: [PhantomWindowCandidate],
        resolvedCandidateWids: Set<CGWindowID>,
        spacelessWids: Set<CGWindowID>
    ) -> Set<Int> {
        // Apps with at least one window known to occupy a Space: any on-screen
        // window, or any window that resolved to a Space.
        var pidsOccupyingSpace = Set<pid_t>()
        for candidate in windowRows where candidate.onScreen || resolvedCandidateWids.contains(candidate.wid) {
            pidsOccupyingSpace.insert(candidate.pid)
        }
        var drop = Set<Int>()
        for candidate in windowRows
        where !candidate.isMinimized
            && !candidate.isTabSibling
            && !candidate.onScreen
            && candidate.hasPhantomTitle
            && spacelessWids.contains(candidate.wid)
            && pidsOccupyingSpace.contains(candidate.pid) {
            drop.insert(candidate.offset)
        }
        return drop
    }

    /// WindowServer ids currently visible on the active Space(s), via one
    /// `CGWindowListCopyWindowInfo` call. Used to skip the per-window Space query
    /// for windows already known to be on screen (and therefore on a Space).
    private static func onScreenWindowIDs() -> Set<CGWindowID> {
        guard let arr = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary] else {
            return []
        }
        var ids = Set<CGWindowID>()
        ids.reserveCapacity(arr.count)
        for entry in arr {
            if let windowNumber = entry[kCGWindowNumber as String] as? Int {
                ids.insert(CGWindowID(windowNumber))
            }
        }
        return ids
    }

    /// A stranded row comes back only if the other rules would keep it, so an app
    /// hidden with ⌘H stays out while "show hidden apps" is off (#196).
    static func isRescuable(bundleID: String?, appHidden: Bool, hasWindow: Bool, _ cfg: Config) -> Bool {
        includes(bundleID: bundleID, isPlaceholder: false, isMinimized: false, appHidden: appHidden, hasWindow: hasWindow, cfg)
    }

    /// Pure index-level core of the stranded-app rescue: the first index of every
    /// app that kept no row at all, skipping apps the user hid deliberately.
    ///
    /// Returning the *first* index keeps the app at its most recent position once
    /// the caller re-admits it, so the rescue never reorders the list. An app with
    /// at least one surviving row needs nothing — it is still reachable.
    static func strandedAppIndices(pids: [pid_t?], kept: [Bool], rescuable: [Bool]) -> [Int] {
        var survivors: Set<pid_t> = []
        for index in pids.indices where kept[index] {
            if let pid = pids[index] { survivors.insert(pid) }
        }
        var rescued: [Int] = []
        var seen: Set<pid_t> = []
        for index in pids.indices {
            guard !kept[index], rescuable[index], let pid = pids[index],
                  !survivors.contains(pid), seen.insert(pid).inserted else { continue }
            rescued.append(index)
        }
        return rescued
    }

    static func includes(bundleID: String?, isPlaceholder: Bool, isMinimized: Bool, appHidden: Bool, hasWindow: Bool = true, _ cfg: Config) -> Bool {
        if isPlaceholder { return true }
        if let bid = bundleID, let mode = cfg.hideModes[bid] {
            switch mode {
            case .always: return false
            case .whenNoWindows: if !hasWindow { return false }
            case .dontHide: break
            }
        }
        if !cfg.showMinimized, isMinimized { return false }
        if !cfg.showHidden, appHidden { return false }
        if !cfg.showWindowless, !hasWindow { return false }
        return true
    }

    /// Same hide + pin reordering for the primed app list. `windowedPids` is
    /// the warm cache's set of pids with at least one catalogued window; with
    /// it present the `whenNoWindows` exceptions and the global windowless
    /// toggle apply exactly as on the visible row list, so a quick ⌘Tab tap
    /// can't activate an app the panel would hide (#112). `nil` means window
    /// state is unknown (cache cold) and counts as "has a window" — missing
    /// data must never hide an app.
    static func filteredApps(_ apps: [NSRunningApplication], _ cfg: Config, windowedPids: Set<pid_t>? = nil) -> [NSRunningApplication] {
        if cfg.isIdentity { return apps }
        let filtered = apps.filter { app in
            includes(
                bundleID: app.bundleIdentifier,
                isPlaceholder: false,
                isMinimized: false,
                appHidden: app.isHidden,
                hasWindow: windowedPids?.contains(app.pid) ?? true,
                cfg
            )
        }
        return ordered(filtered, sort: cfg.sortOrder, pinned: cfg.pinned)
    }

    /// `filteredApps`' order without its filter, so the switcher can place a frontmost
    /// app the filter dropped (#278).
    static func ordered(_ apps: [NSRunningApplication], sort: SwitcherSortOrder, pinned: [String]) -> [NSRunningApplication] {
        let sorted = applySortOrder(apps, sort, name: { $0.localizedName ?? "" }, bundleID: { $0.bundleIdentifier }, pid: { $0.pid })
        guard !pinned.isEmpty else { return sorted }
        return stablePartition(sorted) { app in
            app.bundleIdentifier.flatMap { pinned.firstIndex(of: $0) }
        }
    }

    /// Reorder by the user's global sort preference. `.mru` returns the input
    /// untouched (the caller skips calling it then). `.mruWindows` also returns
    /// the input here — the cross-app window sort is applied later in
    /// `SwitcherController`, which owns the `WindowMRUTracker` it needs.
    /// Alphabetical sorts by app name (case-insensitive); launch order by pid
    /// ascending (older process first). Both are stable on the incoming offset,
    /// so equal keys keep their order — that preserves each app's window
    /// grouping/status ordering.
    static func applySortOrder<T>(
        _ items: [T], _ order: SwitcherSortOrder,
        name: (T) -> String, bundleID: (T) -> String?, pid: (T) -> pid_t?
    ) -> [T] {
        switch order {
        case .mru, .mruWindows:
            return items
        case .alphabetical:
            return sortedStably(items) { name($0).lowercased() }
        case .launchOrder:
            return sortedStably(items) { Int(pid($0) ?? pid_t.max) }
        case .dock:
            return sortedByDock(items, dockBundleIDs: dockBundleIDs(), bundleID: bundleID, pid: pid)
        }
    }

    /// Kept Dock apps in Dock order, then everyone else by pid: the Dock appends
    /// running apps it does not keep in launch order.
    static func sortedByDock<T>(
        _ items: [T], dockBundleIDs: [String],
        bundleID: (T) -> String?, pid: (T) -> pid_t?
    ) -> [T] {
        sortedStably(items) { item in
            if let id = bundleID(item), let index = dockBundleIDs.firstIndex(of: id) { return index }
            return dockBundleIDs.count + Int(pid(item) ?? pid_t.max)
        }
    }

    /// Finder always leads the Dock and is absent from `persistent-apps`.
    static func dockBundleIDs() -> [String] {
        let tiles = UserDefaults(suiteName: "com.apple.dock")?.array(forKey: "persistent-apps") as? [[String: Any]] ?? []
        return ["com.apple.finder"] + tiles.compactMap { ($0["tile-data"] as? [String: Any])?["bundle-identifier"] as? String }
    }

    /// Stable sort: decorate with the original offset and tie-break on it so
    /// equal-key elements keep their incoming order (Swift's `sort` isn't stable).
    static func sortedStably<T, K: Comparable>(_ items: [T], by key: (T) -> K) -> [T] {
        items.enumerated()
            .map { (offset: $0.offset, key: key($0.element), item: $0.element) }
            .sorted { $0.key != $1.key ? $0.key < $1.key : $0.offset < $1.offset }
            .map(\.item)
    }

    /// Lift rows whose app is pinned to the front, in pin order; non-pinned rows
    /// keep their relative order behind them. Placeholders are never pinned.
    /// Stable on offset, so each pinned app's internal window ordering is
    /// preserved. No-op when nothing is pinned. Shared by `filteredRows` and the
    /// `.mruWindows` re-pin in `SwitcherController` (the window-recency sort
    /// reorders the whole list and must restore pins afterwards).
    static func pinnedToFront(_ rows: [SwitcherRow], _ pinnedIDs: [String]) -> [SwitcherRow] {
        guard !pinnedIDs.isEmpty else { return rows }
        return stablePartition(rows) { row in
            row.isPlaceholder ? nil : row.bundleIdentifier.flatMap { pinnedIDs.firstIndex(of: $0) }
        }
    }

    /// Move items with a non-nil rank to the front, ordered by (rank, original
    /// offset); everything else keeps its relative order behind them. Stable on
    /// offset preserves each pinned app's internal window ordering exactly as it
    /// arrives (active window before minimized while `sinkMinimizedWindows` is
    /// on, from the upstream `statusPriority` sort; otherwise whatever order the
    /// caller passed in).
    static func stablePartition<T>(_ items: [T], rank: (T) -> Int?) -> [T] {
        var pinned: [(rank: Int, offset: Int, item: T)] = []
        var rest: [T] = []
        rest.reserveCapacity(items.count)
        for (offset, item) in items.enumerated() {
            if let itemRank = rank(item) {
                pinned.append((itemRank, offset, item))
            } else {
                rest.append(item)
            }
        }
        if pinned.isEmpty { return items }
        pinned.sort { $0.rank != $1.rank ? $0.rank < $1.rank : $0.offset < $1.offset }
        return pinned.map(\.item) + rest
    }
}
