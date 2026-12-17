import AppKit
@preconcurrency import ApplicationServices
import BetterShortcuts
import Carbon.HIToolbox
import Combine
import os

@MainActor
final class SwitcherController: SwitcherViewDelegate {
    /// App-level recovery hook: the live event tap is the revoke detector while
    /// trusted, so the permission waiter can stay asleep until this fires.
    var onAccessibilityRevoked: () -> Void = {}

    enum Phase {
        case idle
        case primed
        case visible

        /// The tap suppresses the trigger chord and routes navigation whenever
        /// the switcher is non-idle — both `.primed` and `.visible`.
        var isSwitching: Bool { self != .idle }
        /// The in-panel action keys (close/quit/minimize/hide/fullscreen) and
        /// letter-jump act only against a panel that is actually on screen. They
        /// must NOT fire during the panel-less `.primed` phase — doing so would
        /// silently sink ⌘W/⌘Q/⌘M/⌘H/⌘F (and bare letters) from the focused app
        /// (issue #16). Only `.visible` presents a panel.
        var presentsPanel: Bool { self == .visible }
        /// `.primed` is the only non-idle phase that shows no panel; the liveness
        /// watchdog force-cancels if `phase` is ever stranded here.
        var isPrimed: Bool { self == .primed }
    }

    enum SwitchSessionKind {
        case none
        case appSwitching
        case windowSwitching
    }

    private let hotkey = HotkeyTap()
    /// Secure-input-immune fallback trigger (see CarbonHotkeyTrigger). Opens and
    /// steps the switcher via a Carbon hot key when the tap is bypassed because
    /// another app holds Secure Event Input (issue #7).
    private let carbonTrigger = CarbonHotkeyTrigger()
    /// Native symbolic hotkeys (⌘Tab etc.) we've currently disabled at the
    /// WindowServer, so teardown / a remap can re-enable exactly those.
    private var disabledSymbolicKeys: [PrivateAPI.SymbolicHotKey] = []
    /// The Carbon chord set last handed to `carbonTrigger.update`. `update` is a
    /// WindowServer op that transiently disables the CGEvent tap (the disable that
    /// can drop a ⌘-up and weld the panel — issue #16), so it must run ONLY on a
    /// genuine change. `syncNativeHotkeyOverride` is re-driven ~1×/s by secure-input
    /// flaps and on every ⌘ up/down via `holdMonitor`, so without this guard the set
    /// is torn down and re-registered constantly. Reset on teardown so an identical
    /// plan re-applies after `carbonTrigger.uninstall`.
    private var lastAppliedChords: [ChordSpec] = []
    /// Polls Secure Event Input while switching. The native-shortcut override (symbolic disable +
    /// Carbon registration) is applied ONLY while it is active — outside it the
    /// tap alone suppresses + triggers ⌘Tab, so the native shortcut is never left
    /// disabled across a crash (see `computeNativeOverridePlan`).
    private let secureInputMonitor = SecureInputMonitor()
    private var secureInputActive = false
    private var activeQuickJumpLetters = Set<Character>()
    /// Polls the hold modifier to detect ⌘-release under Secure Event Input
    /// (where no release event is delivered) and to supply the live hold state
    /// that gates the in-panel Carbon chords. Runs only while the panel is open
    /// under secure input (see `syncNativeHotkeyOverride`).
    private let holdMonitor = HoldModifierMonitor()
    private var holdMonitorRunning = false
    /// Set by the Privacy-pane "Restore macOS keyboard shortcuts" escape hatch.
    /// While set, the native-shortcut override is fully suspended — the system's
    /// ⌘Tab is left enabled and no Carbon chords are registered — so the user gets
    /// their native ⌘Tab back. The tap still opens our switcher under normal
    /// input; only under Secure Event Input does the native switcher win again,
    /// until the next launch (this is in-memory, so a relaunch re-arms the
    /// override). Exists because, always-armed, the override would otherwise
    /// immediately re-disable whatever Restore just re-enabled.
    private var nativeOverrideSuspended = false
    private let swipeTrigger = SwipeTrigger()
    private let spaceSwipeSuppressor = SpaceSwipeSuppressor()
    private let mru = MRUTracker()
    private let windowMRU = WindowMRUTracker()
    /// Unified tab+window recency for the browser-tab-MRU mode (#39),
    /// fed by `tabFocusObserver`, `handleFocusChange`, and tab/window commits.
    private let tabMRU = BrowserTabMRUTracker()
    private lazy var tabFocusObserver = BrowserTabFocusObserver(tracker: tabMRU)
    private let cache = AppCatalogCache()
    private var dockPreviews: DockPreviews?

    private func configureDockPreviews(_ enabled: Bool) {
        dockPreviews?.stop()
        dockPreviews = nil
        guard enabled, !accessibilityRevoked else { return }
        dockPreviews = DockPreviews { [weak self] url in
            guard let self, phase == .idle else { return [] }
            // Dock URLs can omit the directory slash. Include every instance of that bundle.
            let path = url.path
            var windows: [SwitcherRow] = []
            for entry in cache.entries.values where entry.app.bundleURL?.path == path && !entry.app.isTerminated {
                windows += entry.windows.map { SwitcherRow.from(app: entry.app, window: $0) }
            }
            guard !windows.isEmpty else { return [] }
            return CatalogFilter.filteredRows(windows, CatalogFilter.config()).filter { $0.window != nil && $0.cgWindowID != 0 }
        }
    }

    /// Live-refreshes Dock badges (unread counts) and the Handoff row while the
    /// panel is open. Armed only between reveal and close, so it costs nothing when
    /// the switcher is shut.
    private let dockBadgeObserver = DockBadgeObserver()
    private let panel = SwitcherPanel()
    private let view: SwitcherView
    /// Window shelf (#211): the highlighted app's windows, under the switcher.
    private let shelf = SwitcherView(frame: .zero, allowsWindowCapture: true, showsHoverActions: false)
    private let shelfMouse = WindowShelfMouse()
    /// An in-panel mouse-down held while `clickOnMouseUp` waits for the release.
    /// `target` is nil for a press on empty glass or off it, which a drag onto a row can still pick.
    private struct HeldPress {
        let target: SwitcherView.ClickTarget?
        let startedOffGlass: Bool
    }
    private var heldPress: HeldPress?
    private let stack: SwitcherStackView
    private var mirrors: [(panel: SwitcherPanel, stack: SwitcherStackView)] = []

    private func preparePanels(on screen: NSScreen) {
        panel.targetScreen = screen
        let others = Preferences.shared.switcherDisplayMode == .allDisplays
            ? NSScreen.screens.filter { $0.frame != screen.frame } : []
        while mirrors.count > others.count {
            let removed = mirrors.removeLast()
            removed.panel.orderOut(nil)
        }
        let shared = others.isEmpty ? nil : ScreenSelection.sharedLayoutFrame([screen.visibleFrame] + others.map(\.visibleFrame))
        panel.sharedLayoutFrame = shared
        for (index, other) in others.enumerated() {
            if index == mirrors.count {
                let mirror = SwitcherPanel(isMirror: true)
                let content = SwitcherStackView(switcher: SwitcherView(frame: .zero),
                    shelf: SwitcherView(frame: .zero, allowsWindowCapture: true, showsHoverActions: false))
                content.switcher.delegate = self
                content.shelf.delegate = shelfMouse
                mirror.contentView = content
                mirrors.append((mirror, content))
            }
            mirrors[index].panel.targetScreen = other
            mirrors[index].panel.sharedLayoutFrame = shared
        }
    }

    private func eachSwitcher(_ update: (SwitcherView) -> Void) {
        update(view)
        for mirror in mirrors { update(mirror.stack.switcher) }
    }

    private func eachShelf(_ update: (SwitcherView) -> Void) {
        update(shelf)
        for mirror in mirrors { update(mirror.stack.shelf) }
    }

    private func presentPanels() {
        for mirror in mirrors {
            mirror.stack.needsLayout = true
            mirror.panel.present(opacity: effective.panelOpacity)
        }
        panel.present(opacity: effective.panelOpacity)
    }

    private func vanishPanels() {
        for mirror in mirrors { mirror.panel.vanish() }
        panel.vanish()
    }

    private func dismissPanels() {
        for mirror in mirrors { mirror.panel.dismiss {} }
        panel.dismiss { [weak self] in self?.releaseIdleViews() }
    }

    private var shelfHoverGrace: (timer: Timer, index: Int, pid: pid_t?)?
    /// Screen point of the last hover over the switcher, so the grace waits only for a pointer heading down.
    private var lastHoverPoint: NSPoint?
    /// Every app's windows by pid in catalog order, read once and dropped when
    /// the rows are rebuilt or a drilled window closes.
    private var windowsByPidMemo: [pid_t: [SwitcherRow]]?

    private var _phase: Phase = .idle
    /// Set while a ⌘` session hands off to the app switcher, so reopening does
    /// not bump the activation generation and cancel the just-committed window raise.
    private var handingOffWindowPick = false
    private var switchSessionKind: SwitchSessionKind = .none
    private var primedApps: [NSRunningApplication] = []
    private var primedIndex: Int = 0
    /// Net number of primed ⌘Tab steps (forward positive, backward negative).
    /// `primedIndex` walks the app list, which is the right model for the
    /// app-grouped orders but not for `.mruWindows`, where the list is
    /// window-level: there a forward tap must land on the second-most-recent
    /// *window*, not the second app's first window. This raw step count maps
    /// onto the window rows in `reveal()` / `commit()` for that mode, from the current
    /// window (`primedRecencyIndex`). With the current app left out of the list, a forward tap seeds 0.
    private var primedStepDelta: Int = 0
    /// Index the frontmost app would hold in `primedApps` when the list leaves it out,
    /// excluded (#190) or filtered like a windowless Finder (#278), so the app after it
    /// holds that index. nil while the frontmost app is listed.
    private var primedExcludedIndex: Int?
    /// Direction of the first primed press (1 or -1). Middle mode's Space remap
    /// steps off a frontmost middle app this way (#251).
    private var primedFirstDirection = 1
    /// Canonical catalog set for the current reveal. `rows`/`labels` are the
    /// *displayed* derivation (fuzzy-filtered or letter-prefix-reordered);
    /// `baseRows`/`baseLabels` are the unfiltered source so the search query
    /// can widen again on backspace.
    private var baseRows: [SwitcherRow] = [] {
        didSet {
            baseFoldedValid = false
            baseLabelsCache = nil
            // Folded names/titles belong to the previous row snapshot. Release
            // their strings immediately (especially on dismiss after a very
            // large tab expansion) instead of retaining them until the next
            // search keystroke rebuilds the cache. Same for the transient
            // search-time tab expansion, which also holds AX window refs.
            baseFolded.removeAll(keepingCapacity: !baseRows.isEmpty)
            searchExpandedValid = false
            searchExpandedRows.removeAll(keepingCapacity: !baseRows.isEmpty)
            searchExpandedFolded.removeAll(keepingCapacity: !baseRows.isEmpty)
            tabPrefetchGeneration &+= 1
            // Window AXUIElements churn across reveals; drop the prefetch
            // cache so we don't try to drill into a stale element.
            tabPrefetchCache.removeAll()
            tabPrefetchInFlight.removeAll()
        }
    }
    private var baseLabelsCache: [String]?
    /// Rebuilt lazily after `baseRows` or the letter settings change.
    private var baseLabels: [String] {
        if let baseLabelsCache { return baseLabelsCache }
        let labels = RowLabels.labels(for: baseRows)
        baseLabelsCache = labels
        return labels
    }
    /// Diacritic-folded (app name, window title) per `baseRows` entry, rebuilt
    /// lazily when `baseRows` changes so fuzzy search folds each row once per
    /// row-set change rather than re-folding every row on every keystroke.
    private var baseFolded: [(app: String, title: String)] = []
    private var baseFoldedValid = false
    /// Transient browser-tab expansion used only while searching with the
    /// `searchExpandsBrowserTabs` feature on. Browser windows are expanded into
    /// per-tab rows *for the search filter only* — these rows never enter
    /// `baseRows`. Rebuilt lazily (invalidated with `baseRows`) like `baseFolded`.
    private var searchExpandedRows: [SwitcherRow] = []
    private var searchExpandedFolded: [(app: String, title: String)] = []
    private var searchExpandedValid = false
    private var rows: [SwitcherRow] = []
    private var labels: [String] = []
    /// Hint letters to render on tiles — empty when the user disabled letter
    /// hints, so no per-window letter is drawn. The internal `labels` array is
    /// kept populated for search reordering regardless.
    private var displayLabels: [String] { effective.letterHintsEnabled ? labels : [] }
    private var index: Int = 0
    /// The frontmost app's focused window captured at the instant the switcher
    /// opens — before the panel is presented, while the user's real app is still
    /// frontmost. Window-management chords act on THIS ("obecne okno"), not the
    /// highlighted row and not a live `frontmostApplication` read (which returns
    /// BetterCmdTab once our key panel is on screen). Cleared on teardown.
    private var openFocusedWindow: AXUIElement?
    /// AX title captured with `openFocusedWindow`; for browsers this identifies
    /// the active tab without another AppleScript scan.
    private var openFocusedWindowTitle = ""
    /// Target screen for `.activeWindow` — the mode that follows the user rather
    /// than the mouse (#22) — resolved off-main from whichever signal
    /// `ScreenSelection.CaptureNeed` picked for the current Spaces configuration.
    /// nil for the other modes, or until the async read lands. Cleared on teardown
    /// with `openFocusedWindow`.
    private var openTargetScreen: NSScreen?
    /// The app that was frontmost when the switcher opened. On open we activate
    /// BetterCmdTab so the WindowServer renders the Liquid Glass backdrop as
    /// active (an `.accessory`/non-activating app's in-process `appearsActive`
    /// override can't reach the server-side glass). Restored on `cancel()` so
    /// dismissing without picking anything leaves the user exactly where they
    /// were; `commit()`/`commitTab()` clear it because they activate a target
    /// instead. Nil when the previous app was us (Settings window) or unknown.
    private var previousFrontmostApp: NSRunningApplication?
    private var revealTimer: Timer?
    /// Liveness ceiling on the `.primed` phase. `.primed` is non-idle but shows no
    /// panel; its only exits are `reveal()` (driven by `revealTimer` or an off-main
    /// catalog scan landing), a ⌘-release commit, or Esc/Return — every one a
    /// fragile single async/user event. If one is lost (a dropped reveal under a
    /// starved runloop, a ⌘-up never delivered to a deaf tap under Secure Event
    /// Input), `phase` welds to `.primed`: `switchingFlag` stays set, the next
    /// ⌘Tab can't re-open, and the switcher is wedged. This watchdog force-cancels
    /// back to `.idle` if `.primed` ever outlives a hard ceiling. Armed/disarmed on
    /// the `.primed` edge from the single `phase` chokepoint (issue #16).
    private var primedWatchdog: Timer?
    /// Hard ceiling for the `.primed` phase — comfortably above the configurable
    /// `revealDelay` (clamped to 0…500 ms) and any off-main first-scan, so it
    /// only ever fires on a genuine strand, never on a legitimately slow open.
    private static let primedWatchdogTimeout: TimeInterval = 1.5
    /// Liveness backstop for a stranded `.visible` release-to-commit panel — the
    /// `.visible` twin of `primedWatchdog`. The keyboard ⌘Tab panel closes on the
    /// ⌘-release `flagsChanged`, delivered under NORMAL input by the CGEvent tap
    /// alone (a single edge-triggered event). If that one event is ever dropped —
    /// the tap was disabled-by-timeout at that instant, transient deafness, a
    /// Secure-Event-Input flap — the panel welds into `.visible`:
    /// `panelPresentedFlag` stays set and the tap then swallows ⌘W/⌘Q/⌘M/⌘H/⌘F +
    /// letter-jump system-wide, the "Cmd+Q/W stop working after a while" failure
    /// (issue #16). `primedWatchdog` recovers only `.primed`; `HoldModifierMonitor`
    /// polls the release only under Secure Event Input — so `.visible` under normal
    /// input had no recovery. `.visible` has no fixed ceiling (the user may hold ⌘
    /// while deciding for an unbounded time), so this can't be a timeout: it polls
    /// the live physical modifier on a relaxed cadence and commits only once ⌘ is
    /// actually up. Armed only for a held-chord, non-parked panel under normal
    /// input (see `shouldArmVisibleReleaseBackstop`); `nil` otherwise, so a closed
    /// switcher schedules no timer.
    private var visibleReleaseBackstop: Timer?
    /// Relaxed poll cadence for `visibleReleaseBackstop`. The tap is the instant
    /// fast path that commits the common case; this only catches a *dropped*
    /// release, where ~0.2 s of extra latency on an already-glitched event is
    /// invisible — so ~5 Hz is plenty (not `HoldModifierMonitor`'s 33 Hz held
    /// tier, which exists only because there the poll is the sole commit signal),
    /// keeping the main-thread wake count low while the panel is briefly up.
    private static let visibleReleaseBackstopInterval: TimeInterval = 0.2
    /// Last time the user actively *steered* a visible panel (navigation, search
    /// edit, drill nav — see `noteSteeringActivity`). Under Secure Event Input the
    /// release-to-commit backstop force-closes a panel that has gone this long
    /// without steering, so a panel welded open by a STUCK `CGEventSource.flagsState`
    /// (the tap was deaf across the real ⌘-release, leaving the modifier reported as
    /// still held — which defeats every flagsState-based recovery, incl. PR #67)
    /// still self-heals and the tap stops swallowing ⌘W/⌘Q (issue #16). Under NORMAL
    /// input the session ∪ HID state (`holdFlags`) is reliable, so this stamp drives
    /// nothing — a held ⌘ keeps the panel up for as long as the user wants, with no
    /// idle ceiling.
    private var lastVisibleActivity: Date?
    /// When the current panel became visible. Unlike `lastVisibleActivity` this is
    /// never bumped afterwards, so it measures the true age of the open, which is
    /// what `adoptLateTargetScreen` needs to decide whether a screen capture is
    /// still early enough to act on.
    private var visibleSince: Date?
    /// When Secure Event Input last cleared (ON→OFF) while a panel was open. The
    /// no-interaction force-close is normally SEI-only, but a ⌘-release dropped
    /// during an SEI-deaf window can leave `CGEventSource.flagsState` latched
    /// ⌘-held even AFTER SEI clears — welding the panel with neither backstop escape
    /// live (the fast path reads the lie, the force-close was SEI-gated). Stamped on
    /// the SEI→OFF edge so the force-close also covers a bounded window past it, and
    /// cleared on panel close so it can't yank a later, unrelated panel (issue #16).
    private var lastSecureInputClearedAt: Date?
    /// No-interaction ceiling for the secure-input force-close above. Generous enough
    /// that an actively-steered panel never hits it (any nav refreshes the stamp),
    /// short enough to bound how long ⌘W can be eaten when flagsState is stuck.
    /// `nonisolated` so the pure `shouldForceCloseStrandedVisible` gate can read it.
    nonisolated private static let visibleStrandCeiling: TimeInterval = 4
    /// How long after Secure Event Input clears the no-interaction force-close stays
    /// armed, to catch a `flagsState` ⌘-held latch that survives the SEI→OFF edge
    /// (issue #16). A few seconds past the ceiling: the latch resolves on the user's
    /// next physical ⌘ press+release, so it need not be long. Must exceed
    /// `visibleStrandCeiling` or the window would close before `idle` can pass it.
    /// `nonisolated` for the pure gate.
    nonisolated private static let postSecureLatchWindow: TimeInterval = 8
    private var currentMetrics: SwitcherMetrics = .baseline
    private var letterBuffer: String = ""
    private var letterBufferTimer: Timer?
    /// Fuzzy-search mode (entered with `/`). While active, typed characters
    /// build `searchQuery` and the displayed rows are filtered by fuzzy match
    /// on app name + window title.
    private var searchActive: Bool = false
    private var searchQuery: String = ""
    /// Set once the switcher has detached from the held modifier in
    /// `.stayOpen` search mode: from then on, releasing ⌘ (or any other
    /// modifier) no longer commits — only Return or a mouse click does.
    /// (The secure-input Carbon chords no longer key off this: they gate on the
    /// live hold modifier + the search/drill mode, re-synced from the poller and
    /// the search/drill transitions.)
    ///
    /// Sticky transitions happen mid-`.visible` with no phase edge (mouse detach,
    /// stay-open park, drill enter/exit), and they flip whether releasing ⌘ would
    /// still commit — so the `didSet` re-syncs `visibleReleaseBackstop` (issue #16).
    private var stickyOpen = false {
        didSet { if stickyOpen != oldValue { syncVisibleReleaseBackstop() } }
    }
    /// `stickyOpen` snapshotted at drill entry so exiting the drill (e.g. the
    /// `\` toggle while ⌘ is still held) restores the pre-drill detach state
    /// instead of leaving `applyDrill`'s forced `stickyOpen = true` set — which
    /// would strand the panel open because the modifier release no longer commits.
    private var stickyOpenBeforeDrill = false
    /// Browser tab drill-in state. While `tabDrillActive`, nav keys (Cmd+Tab,
    /// Cmd+Left/Right, arrows) step `tabIndex` inside the highlighted row's
    /// `tabs` array instead of changing the app selection. Reset on every row
    /// change, dismiss, and `baseRows` swap.
    ///
    /// Drilling in/out flips whether releasing ⌘ commits (the drill commits the
    /// highlighted tab on release even though it forces `stickyOpen`), so the
    /// `didSet` re-syncs `visibleReleaseBackstop` on those edges (issue #16).
    private var tabDrillActive: Bool = false {
        didSet { if tabDrillActive != oldValue { syncVisibleReleaseBackstop() } }
    }
    private var tabIndex: Int = 0
    private var tabTitles: [String] = []
    private var tabStripItems: [TabStripItem] = []
    /// Transient, non-interactive message shown in the tab-strip region (e.g.
    /// "grant Automation access") when a browser drill can't read tabs. Distinct
    /// from `tabDrillActive`: presenting it never enables tab navigation.
    private var tabDrillHint: String?
    /// Tab AX elements located by `WindowEnumerator.tabs(in:)` on drill-in.
    /// Held here (not on `SwitcherRow`) because they're resolved lazily —
    /// browsers nest the tab group too deep for the per-reveal AX scan to
    /// touch them affordably. Empty for browser-family rows since those use
    /// AppleScript-by-index activation.
    private var liveTabElements: [AXUIElement] = []
    /// Source of the current drill-in. `appleScript` → activate by index via
    /// `BrowserTabs.activateTab`. `accessibility` → AX press on
    /// `liveTabElements[tabIndex]`. `windows` → native window tabs: each
    /// `liveTabElements[i]` is a real NSWindow; raising it selects that tab.
    /// `appWindows` → applications-only window drill (#80): the strip lists the
    /// selected app's catalogued windows; committing activates
    /// `drillWindowRows[tabIndex]`. Picked once per drill, never crossed.
    private enum TabDrillBackend: Sendable { case appleScript, accessibility, windows, appWindows }
    private var tabDrillBackend: TabDrillBackend = .accessibility
    /// The pid-filtered, window-MRU-sorted rows the `.appWindows` strip was
    /// built from, index-aligned with `tabTitles`. Non-empty only while an
    /// `.appWindows` strip is up; each row carries its enumeration-time
    /// CGWindowID so the SLPS raise fallback survives a stale AX element.
    private var drillWindowRows: [SwitcherRow] = []
    /// The window `applyDrill` built the current tab strip against. `commitTab`
    /// re-validates that the selected row still points at this window before
    /// pairing it with the captured tab elements — a background refresh can move
    /// the selection off the drilled row (the drilled app quits, or a re-sort
    /// reorders rows) while the strip stays open, which would otherwise activate
    /// the wrong window or a different app. Cleared whenever the drill ends.
    private var drillWindow: AXUIElement?
    /// Background prefetch of tab titles keyed by AXUIElement window
    /// identity. Populated when selection lands on a tab-capable row so that
    /// the eventual `\` finds the work already done. Cleared when the panel
    /// dismisses or the base row set changes.
    private struct TabPrefetch {
        let titles: [String]
        let faviconKeys: [String?]
        let liveTabs: [AXUIElement]
        let backend: TabDrillBackend
    }
    /// AXUIElement is a thread-safe CF proxy to another process, but the legacy
    /// Accessibility headers do not declare Sendable. This wrapper is used only
    /// to carry an immutable snapshot into a bounded background read.
    private struct SendableAXElements: @unchecked Sendable {
        let values: [AXUIElement]
    }
    private var tabPrefetchCache: [AXRef: TabPrefetch] = [:]
    /// Windows with a drill fetch already in flight — a repeated backslash
    /// press on a slow browser row must not spawn a second osascript
    /// round-trip for the same window.
    private var tabDrillFetchInFlight = Set<AXRef>()
    private var tabPrefetchInFlight: Set<AXRef> = []
    /// Invalidates timers/workers built against an older `baseRows` snapshot,
    /// even when that row refresh happens within the same reveal generation.
    private var tabPrefetchGeneration: UInt64 = 0
    private var tabPrefetchTimer: Timer?
    /// Inline browser-tab expansion (`expandBrowserTabsAsWindows`). Browser tabs
    /// aren't separate NSWindows, so each browser window's tab titles are fetched
    /// off-main via Apple Events and cached here, keyed by the parent window's AX
    /// element. An empty array is a negative cache (no tabs / fetch failed). The
    /// cache PERSISTS across panel opens. In-flight keys persist until their
    /// watchdog-bounded worker actually finishes too: clearing them on dismiss
    /// let a rapid reopen spawn a duplicate osascript scan, and the older result
    /// could then overwrite the newer one. `browserTabsCacheStamp` throttles the
    /// background re-scan that keeps the cache fresh.
    private struct CachedBrowserTabs {
        var tabs: [BrowserTabInfo]
        var activeIndex: Int
        var fetchedAt: TimeInterval
    }
    private var browserTabsCache: [AXRef: CachedBrowserTabs] = [:]
    private var browserTabsFetchInFlight: Set<AXRef> = []
    /// Monotonic timestamp (systemUptime) of the last successful tab fetch per
    /// window. A window is re-scanned only when its entry is older than
    /// `browserTabsCacheTTL`, bounding osascript spawns across rapid re-opens.
    private static let browserTabsCacheTTL: TimeInterval = 3.0
    /// Active-tab index per cached browser window, parallel to `browserTabsCache`.
    /// Lets a window-MRU fast tap into a browser land on the tab the user left on
    /// instead of snapping to tab 1 when post-expansion title matching misses (#39).
    /// Monotonic time of the last *forced* (event-driven) browser-tab scan. A
    /// forced scan (a browser-window title change while the panel is open, which
    /// fires when a tab is opened/closed/switched) bypasses the per-window TTL so
    /// the rows sync near-instantly — but page-load title churn can fire many
    /// such events a second, so a forced scan is rate-limited to this interval to
    /// keep osascript spawns (and CPU) bounded.
    private var lastForcedBrowserScanAt: TimeInterval = 0
    private static let forcedBrowserScanMinInterval: TimeInterval = 0.4
    private var windowsOnlyMode: Bool = false
    private var windowsOnlyPid: pid_t?
    private var windowsOnlyPrimedDelta: Int = 0

    /// Active scope for a scoped-shortcut open (#3). Non-nil only between a
    /// scoped open and the next return to idle; while set, every row set
    /// (`reveal`, background `applyFullSnapshot`) is post-filtered to this
    /// subset. nil for normal ⌘Tab opens, so the standard path is unaffected.
    private var activeScope: SwitchScope?
    /// Frontmost app's pid captured when a scoped open started — used by the
    /// `.currentAppWindows` scope (we're an accessory app, so the frontmost at
    /// trigger time is the user's real app, not us).
    private var scopeFrontPid: pid_t?

    /// Per-shortcut behavioral override (#74), resolved into a `CatalogFilter.Config`
    /// when a trigger fires and threaded into the off-main catalog filter for this
    /// reveal. `nil` when the firing shortcut has no override — the catalog then
    /// reads the global config, so the common ⌘Tab path is byte-identical.
    private var activeFilterConfig: CatalogFilter.Config?
    /// Per-shortcut appearance + reveal-time behavioral snapshot (#74). Rebuilt at
    /// each trigger; resolves to the globals when the shortcut has no override.
    private var effective: EffectiveSettings = .defaults
    /// The profile whose in-panel action keys (#5) are currently applied to the
    /// tap. Set per trigger and reset to `.switchApps` at idle; read by
    /// `pushPanelKeyBindings` and `panelActionSpecs` (secure-input native path).
    /// Defaults to `.switchApps` — the profile the gesture-opened apps switcher uses.
    private var activeTarget: SwitchTarget = .switchApps
    /// Last keycode→action map and search / tab-drill keycodes pushed to the tap,
    /// so an unchanged push (the common case) skips the cross-thread lock write.
    private var lastPanelKeyMap: [Int64: HotkeyTap.PanelActionKey] = [:]
    /// `nil` until the launch push, so the first push always reaches the tap even
    /// when every key resolves to "cleared".
    private var lastSpecialPanelKeys: HotkeyTap.SpecialPanelKeys?

    /// Signatures of windows the user just closed locally. Any cache refresh
    /// completing before the AX close has propagated would otherwise re-add
    /// the row (flicker). Each entry is dropped once the cache agrees the
    /// window is gone, or after `tombstoneTTL` as a fallback for closes that
    /// silently fail. Matching uses CGWindowID when available and falls back
    /// to (pid, title) — CGWindowID can transiently come back 0 on a freshly
    /// destroyed AX element, which would otherwise let the row slip through.
    private struct ClosedWindowSignature {
        let pid: pid_t
        let cgWindowId: CGWindowID
        let title: String
        let recordedAt: Date
    }
    private var closedTombstones: [ClosedWindowSignature] = []
    private let tombstoneTTL: TimeInterval = 2.0
    /// pids of apps the user quit from the switcher. Their rows are dropped
    /// immediately so the app doesn't linger as a windowless row during the gap
    /// between its windows closing and the process terminating; refreshes filter
    /// these out until `handleAppTerminated` (or a safety timeout, for a quit a
    /// save dialog vetoed) clears the pid.
    private var quittingPids: Set<pid_t> = []
    private let quitSuppressTTL: TimeInterval = 2.0

    /// Monotonic token bumped on every `reveal()` and `cancel()`. Background
    /// callbacks capture the value at dispatch time and bail out on return if
    /// the token has changed — prevents rapid Cmd+Tab → Esc → Cmd+Tab from
    /// landing stale rows after a fresh reveal.
    private var revealGeneration: UInt64 = 0

    private var cancellables = Set<AnyCancellable>()
    /// Block-based notification registrations are retained by their centers.
    /// Keep the tokens so controller teardown removes the registrations instead
    /// of leaving process-lifetime weak-self closures behind.
    private var notificationObservers: [NSObjectProtocol] = []
    private var workspaceObservers: [NSObjectProtocol] = []
    private var didShutdown = false

    /// Tap-vs-hold threshold, user-tunable. Read live so a settings change takes
    /// effect on the next chord without restart.
    var revealDelay: TimeInterval { Double(Preferences.shared.revealDelayMs) / 1000.0 }

    /// How long a typed letter-jump prefix survives before it expires. Read live
    /// so a settings change takes effect on the next keystroke without restart.
    var letterChainTimeout: TimeInterval { Double(Preferences.shared.letterChainTimeoutMs) / 1000.0 }

    /// Debounce between a title-change signal and the visible-title refresh
    /// (see `scheduleVisibleTitleRefresh`). Read live so a settings change
    /// applies to the next title burst without restart.
    var titleRefreshDebounce: TimeInterval { Double(Preferences.shared.titleRefreshIntervalMs) / 1000.0 }

    /// Frontmost app's focused window, resolved off-main during the primed phase
    /// (overlapping the reveal delay) so `reveal()` doesn't block its critical
    /// path on the synchronous AX read. Consumed and cleared by `reveal()`.
    private var prefetchedFocusedWindow: AXUIElement?
    private var prefetchedFocusedWindowTitle = ""
    /// Target screen resolved during the primed prefetch for `.activeWindow`,
    /// copied into `openTargetScreen` by `reveal()` (mirrors
    /// `prefetchedFocusedWindow`).
    ///
    /// Carries the `CaptureNeed` it was resolved for, because that can change
    /// between the prefetch and the reveal that consumes it — the user switches
    /// display mode, or (rarely) the separate-Spaces setting flips. The two needs
    /// follow different signals (menu bar vs. app window geometry), so a screen
    /// captured for the other one is not a usable answer and `reveal()` drops it.
    private var prefetchedTarget: (need: ScreenSelection.CaptureNeed, screen: NSScreen)?
    /// Token bumped per primed chord so a stale off-main focused-window capture
    /// from an earlier chord can't land on a newer one.
    private var focusedWindowCaptureGen: UInt64 = 0
    /// Whether the current open session was started by a held trigger chord
    /// and therefore relies on release-to-commit. Gesture opens set this false.
    private var primedByHeldChord = false
    /// The recorded hold modifier for the active scoped shortcut. Core shortcuts
    /// use `HotkeyTap.Config`; scoped shortcuts arrive through Carbon instead.
    private var scopedHoldModifierMask: CGEventFlags?

    init() {
        view = SwitcherView(frame: .zero)
        stack = SwitcherStackView(switcher: view, shelf: shelf)
        panel.contentView = stack
        view.delegate = self
        shelfMouse.controller = self
        shelf.delegate = shelfMouse
        let resignKeyObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.phase == .visible, self.panel.isVisible else { return }
                self.panel.makeKeyAndOrderFront(nil)
            }
        }
        notificationObservers.append(resignKeyObserver)
        // Display config changed — monitor (re)connected, resolution / HiDPI
        // scaling / DDC mode swap. If the switcher is showing, recompute metrics
        // for the new active screen and reposition; otherwise the next reveal
        // picks up correct values automatically since `reveal()` rebuilds
        // metrics from `SwitcherPanel.preferredScreen()` each time.
        let screenParametersObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleScreenParametersChange()
            }
        }
        notificationObservers.append(screenParametersObserver)
        // Prune the visible panel the moment an app actually terminates. The
        // post-action refresh is a fixed 250ms guess that misses apps which
        // quit slowly (confirmation dialog, slow teardown) — their row lingered
        // until the next reveal. This removes it exactly when the app is gone.
        let terminationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.pid
            MainActor.assumeIsolated {
                guard let self, let pid else { return }
                self.handleAppTerminated(pid: pid)
            }
        }
        workspaceObservers.append(terminationObserver)
        // Re-render the visible panel when an app hides or unhides. An app that
        // hides itself when its last window closes (Electron apps) would
        // otherwise keep showing the just-closed "no window" state until the
        // next reveal — `SwitcherRow.isHidden` is read live, so re-rendering the
        // current rows is enough to flip the status glyph the instant it hides.
        for name in [NSWorkspace.didHideApplicationNotification, NSWorkspace.didUnhideApplicationNotification] {
            let observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] note in
                let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.pid
                MainActor.assumeIsolated {
                    guard let self, let pid else { return }
                    self.handleAppHiddenChanged(pid: pid)
                }
            }
            workspaceObservers.append(observer)
        }
        // Track every app activation live — a Dock click, a click on another
        // app's window, or ⌘Tab from any source — so the app-MRU order is
        // always current. Without this, `mru.order` only self-corrects lazily
        // via `syncFrontmost()` when the switcher opens, which reads
        // `NSWorkspace.frontmostApplication`; that value lags briefly after a
        // Dock switch, so a fast ⌘⇥ right after switching via the Dock reads a
        // stale frontmost and steps from the wrong anchor (wrong target app and
        // window). Bumping here pins `mru.order[0]` to the real frontmost the
        // instant it changes, and refreshes the activated app's focused window
        // in the window-MRU, so the next chord starts from the correct app.
        // Self-activation (our own panel becoming key) is skipped — it must
        // never claim MRU[0]. Also recompute the "Ignore shortcuts" suppression
        // here since the frontmost app just changed.
        let selfPid = getpid()
        let activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.pid
            MainActor.assumeIsolated {
                guard let self else { return }
                if let pid, pid != selfPid {
                    self.mru.bump(pid)
                    self.handleFocusChange(pid: pid)
                }
                self.updateTriggerSuppression()
            }
        }
        workspaceObservers.append(activationObserver)
        // The active Space flipping (full-screen enter/exit is its own Space)
        // affects trigger suppression, so refresh it on every Space change.
        let activeSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.updateTriggerSuppression()
                // The memoized Space resolution (100 ms TTL) was computed for the
                // Space we just left; drop it so a reveal right after the flip
                // resolves against the new active Space instead of filtering a
                // scoped list to empty. No-op cost when the scope is `.allSpaces`
                // (that path never memoizes an allow-set that hides anything).
                CatalogFilter.invalidateSpaceMemo()
                // A panel already open across the flip still holds rows filtered
                // for the old Space (#199); no-op unless the panel is visible.
                self.scheduleVisibleRefresh()
            }
        }
        workspaceObservers.append(activeSpaceObserver)
    }

    private func handleAppHiddenChanged(pid: pid_t) {
        guard phase == .visible, baseRows.contains(where: { $0.pid == pid }) else { return }
        // No re-sort needed under either setting (see `statusPriority`): with
        // "move hidden apps to the bottom" on, the app that fires this has
        // already gone windowless and hidden shares that bucket; with it off,
        // hiding isn't a bucket input at all. Only the live glyph changes, so
        // `refreshDisplay` re-renders from the current `baseRows`.
        refreshDisplay()
    }

    private func handleAppTerminated(pid: pid_t) {
        // Invalidate a focused-window resolve that started for this process.
        // The PID may be recycled before its bounded AX read lands; without a
        // per-flight token that late result could be attributed to the new app.
        focusSyncTokens.removeValue(forKey: pid)
        // The app is gone — stop suppressing it (no-op if it was a window close,
        // not a quit). Done before the guard so an optimistically-removed quit
        // pid is always cleared.
        quittingPids.remove(pid)
        guard phase == .visible, baseRows.contains(where: { $0.pid == pid }) else { return }
        baseRows.removeAll { $0.pid == pid }
        if baseRows.isEmpty {
            cancel()
            return
        }
        refreshDisplay()
    }

    private func handleScreenParametersChange() {
        // Any visible panel tracks screen changes — including an empty fuzzy
        // search result and the zero-row "No open windows" state (#31), which
        // would otherwise keep the old screen's frame and metrics.
        guard phase == .visible else { return }
        applySessionScreen(resolveSessionScreen())
    }

    /// UserDefaults key recording which symbolic-hotkey ids we left disabled, so
    /// a launch following an unclean exit can restore them. See `SymbolicHotkeyGuard`.
    private static let persistedDisabledKey = "Switcher.disabledSymbolicHotKeys"

    /// Count of consecutive CGEvent-tap install retries in flight, capped so a
    /// permanently denied tap doesn't spin forever (the Carbon fallback still
    /// drives the trigger meanwhile).
    private var hotkeyTapRetries = 0
    private static let maxHotkeyTapRetries = 5
    /// Guards `handleTapDisabledStorm` against re-entry: a burst can post several
    /// storm callbacks to main before the first one tears the tap down, and
    /// without this each would schedule its own re-arm — leaking taps/threads.
    /// Cleared once a tap install succeeds (`reinstallHotkeyTap` / retry).
    private var tapStormRecovering = false
    /// The pending `scheduleHotkeyTapRetry` work, held so a revoke (or a
    /// successful re-arm) can CANCEL an in-flight retry before it fires. Without
    /// this a stale retry can install a second tap over a freshly re-armed one,
    /// orphaning the first — a leaked, still-enabled session tap + its thread.
    private var hotkeyTapRetryWork: DispatchWorkItem?
    /// Latches `handleAccessibilityRevoked` so concurrent tap callbacks collapse to ONE
    /// teardown instead of repeating the WindowServer re-enable IPC + the
    /// UserDefaults write. Cleared on the next successful re-arm.
    private var accessibilityRevoked = false
    /// Pending bounded re-arm of the space-swipe suppressor after a transient
    /// (AX-trusted) storm; cancellable on revoke/re-grant. See
    /// `handleSwipeSuppressorStorm`.
    private var swipeSuppressorReArmWork: DispatchWorkItem?
    private var swipeSuppressorReArmRetries = 0
    private static let maxSwipeSuppressorReArms = 3

    func start() {
        // The crash-safety guard install + stale symbolic-hotkey heal moved to
        // `AppDelegate.applicationDidFinishLaunching`: they must run before the
        // Accessibility-gated boot (their WindowServer IPC needs no AX) so a
        // crash-then-revoke still restores the user's native ⌘Tab on next launch.
        mru.start()
        windowMRU.start()
        cache.start(mru: mru)
        Preferences.shared.$dockPreviews
            .removeDuplicates()
            .sink { [weak self] in self?.configureDockPreviews($0) }
            .store(in: &cancellables)
        // Focus changes don't change any app's window set, so the cache routes
        // them here instead of paying a full per-pid AX re-scan: just nudge the
        // per-app window-MRU so the next reveal orders windows correctly.
        cache.onFocusChanged = { [weak self] pid in
            self?.handleFocusChange(pid: pid)
        }
        // A window title changed while the switcher is open — refresh the
        // displayed titles (debounced) so they stay live, e.g. a browser tab
        // finishing load while the user scans rows.
        cache.onVisibleTitleChanged = { [weak self] in
            self?.scheduleVisibleTitleRefresh()
        }
        // Browser-tab MRU (#39): the always-on browser title observer only runs
        // when both the feature and tab-expansion are on. Driven live from the
        // pref pair; off by default, so a disabled feature costs nothing.
        updateBrowserTabMRUObserver()
        Preferences.shared.$browserTabMRU
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateBrowserTabMRUObserver() }
            .store(in: &cancellables)
        Preferences.shared.$expandBrowserTabsAsWindows
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateBrowserTabMRUObserver() }
            .store(in: &cancellables)
        // A Dock badge (unread count) changed while the panel is open — re-read
        // the badges and repaint so counts stay live without reopening.
        dockBadgeObserver.onBadgesChanged = { [weak self] in
            self?.scheduleVisibleBadgeRefresh()
        }
        RecentlyClosedStore.shared.start()
        // Wire the tap callbacks BEFORE install(): the tap thread reads these
        // plain closure vars unsynchronized, and install() returns with the tap
        // already consuming events — assigning after would race a chord held at
        // boot (same ordering discipline as spaceSwipeSuppressor below).
        hotkey.onEvent = { [weak self] event in
            guard let self else { return }
            self.handle(event)
        }
        // While recording, the tap consumes the chord and hands it back here as a
        // CGEvent. Re-post it as an NSEvent so the active RecorderCocoa (which
        // listens via an in-app monitor) captures it — system-reserved combos
        // like ⌘Tab never reach that monitor on their own.
        hotkey.onRecordingKeyDown = { cgEvent in
            guard let nsEvent = NSEvent(cgEvent: cgEvent) else { return }
            NSApp.postEvent(nsEvent, atStart: true)
        }
        // Mirror the tap's reserved-letter set (in-panel action keys + ⌘F,
        // recomputed on every binding/layout change) into RowLabels so hint
        // generation never assigns a letter that's bound to an action.
        hotkey.onReservedLettersChanged = { letters in RowLabels.setReserved(letters) }
        // Persistent mappings affect only the open panel. Mirror them into the
        // label generator and rebuild live if config-file sync changes them.
        RowLabels.setCustomMappings(Preferences.shared.quickJumpLettersByBundleID)
        RowLabels.setExcludedBundleIDs(Set(Preferences.shared.letterHintExcludedBundleIDs))
        Preferences.shared.$quickJumpMappings
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                RowLabels.setCustomMappings(Preferences.shared.quickJumpLettersByBundleID)
                self?.rebuildLabelsIfVisible()
            }
            .store(in: &cancellables)
        // Same live-mirror path for the letter-hint exclusion list: apply on
        // change and rebuild the open panel so a settings edit lands at once.
        Preferences.shared.$letterHintExcludedBundleIDs
            .receive(on: DispatchQueue.main)
            .sink { [weak self] ids in
                RowLabels.setExcludedBundleIDs(Set(ids))
                self?.rebuildLabelsIfVisible()
            }
            .store(in: &cancellables)
        // The tap reported a re-enable storm (it keeps getting disabled — most
        // often because Accessibility was revoked under an active session tap).
        // Recover on main so the spinning tap thread can't keep freezing the
        // whole system on WindowServer IPC.
        hotkey.onTapDisabledStorm = { [weak self] in self?.handleTapDisabledStorm() }
        if !hotkey.install() {
            // A failed tap install (e.g. Accessibility lost in the TOCTOU window
            // between the waiter's trust check and here, or a transient
            // WindowServer hiccup) must NOT abort the rest of `start()`. Bailing
            // skipped the Carbon fallback wiring below — the very trigger that
            // survives Secure Event Input — leaving the app dead with no retry.
            // Wire everything anyway (the tap setters just stage state the tap
            // reads once it comes up) and retry the tap on a short backoff.
            Log.switcher.error("CGEventTap installation failed — Accessibility not trusted? Wiring Carbon fallback and retrying the tap.")
            scheduleHotkeyTapRetry()
        }
        // The Carbon fallback drives the same handler as the tap.
        carbonTrigger.onEvent = { [weak self] event in
            guard let self else { return }
            guard AccessibilityCheck.isTrusted else {
                self.handleAccessibilityRevoked()
                return
            }
            self.handle(event)
        }
        syncSpaceShortcuts()
        // Scoped-shortcut triggers open the switcher pre-filtered (#3).
        ScopedSwitch.onTrigger = { [weak self] id, scope, name in
            self?.openScoped(id: id, scope: scope, shortcutName: name)
        }
        // User-invoked recovery from the Privacy pane: re-enable every native
        // symbolic hotkey we may have disabled, in case a prior unclean exit
        // left the system ⌘Tab stuck. Re-syncs the live override afterwards so
        // the current trigger re-disables only what it actually needs.
        NotificationCenter.default.publisher(
            for: Notification.Name("BetterCmdTab_restoreNativeShortcuts")
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in self?.restoreNativeShortcutsThenResync() }
        .store(in: &cancellables)
        // Seed Secure Event Input once. The phase chokepoint arms its poll only
        // while switching, when a transition can affect input handling.
        secureInputMonitor.onChange = { [weak self] active in self?.handleSecureInputChange(active) }
        secureInputActive = secureInputMonitor.refresh()
        // The hold-modifier poller feeds the same release path as the tap's
        // flagsChanged (commit / detach / drill-commit), and re-syncs the
        // registered chord set as the modifier goes up or down.
        holdMonitor.onRelease = { [weak self] in self?.handle(.releaseCmd) }
        // Re-sync the registered chords whenever the hold modifier goes up or down
        // so the in-panel parity set precisely tracks it — in particular, a panel
        // opened without the modifier (gesture, seeded `assumeHeld`) drops
        // its parity chords on the first poll instead of leaving ⌘-qualified keys
        // registered while the modifier is up. The redundant re-register on a
        // commit (the release also closes the panel) is a cheap rare-path cost.
        holdMonitor.onHoldChange = { [weak self] _ in self?.syncNativeHotkeyOverride() }
        pushHotkeyConfig()
        // In-panel action keys (#5) and window-management chords (#7) are
        // BetterShortcuts names; derive the tap's keycode maps from their stored
        // shortcuts now. The shortcutByNameDidChange subscription below re-runs
        // these whenever any shortcut changes.
        pushPanelKeyBindings()
        pushWindowMgmtBindings()
        // The BetterShortcuts recorders persist the user's trigger choices and
        // post this notification on change — re-derive the tap config and the
        // in-panel (#5) / window-management (#7) keycode maps live.
        NotificationCenter.default.publisher(
            for: Notification.Name("BetterShortcuts_shortcutByNameDidChange")
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self else { return }
            syncSpaceShortcuts()
            pushHotkeyConfig()
            pushPanelKeyBindings()
            pushWindowMgmtBindings()
        }
        .store(in: &cancellables)
        // Put the tap into recording mode while a recorder is capturing so the
        // chord is forwarded to the recorder instead of triggering the switcher.
        NotificationCenter.default.publisher(
            for: Notification.Name("BetterShortcuts_recorderActiveStatusDidChange")
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] note in
            let active = (note.userInfo?["isActive"] as? Bool) ?? false
            self?.hotkey.setRecording(active)
        }
        .store(in: &cancellables)
        // Experimental swipe trigger: wire the callback and enable/disable it
        // live from the preference.
        swipeTrigger.onSwipe = { [weak self] delta in
            self?.triggerFromGesture(delta: delta)
        }
        swipeTrigger.onRowSwipe = { [weak self] delta in
            // Same as ↑/↓: a row in a multi-row grid, linear otherwise (#218).
            guard let self, self.phase == .visible else { return }
            self.advanceVerticalOrLinear(by: delta)
        }
        swipeTrigger.onCommit = { [weak self] in
            self?.commit()
        }
        swipeTrigger.setReverseDirection(Preferences.shared.swipeReverseDirection)
        swipeTrigger.setCommitOnRelease(Preferences.shared.swipeCommitOnRelease)
        swipeTrigger.setSensitivity(Preferences.shared.swipeSensitivity)
        swipeTrigger.setFingerCount(Preferences.shared.swipeFingerCount)
        // Only "open switcher" scrubs continuously; the other modes fire once
        // per swipe (one Space jump / one app flip).
        swipeTrigger.setOneShot(Preferences.shared.swipeMode != .openSwitcher)
        swipeTrigger.setEnabled(Preferences.shared.experimentalSwipeTrigger)
        // Wire the storm callback before installing the tap so a disable burst
        // (e.g. on AX revoke) tears it down instead of freezing the system.
        spaceSwipeSuppressor.onTapDisabledStorm = { [weak self] in self?.handleSwipeSuppressorStorm() }
        // Gate on swipeTrigger.isInstalled (set by setEnabled above), AX trust, and
        // the pref — see updateSwipeSuppressor.
        updateSwipeSuppressor()
        Preferences.shared.$experimentalSwipeTrigger
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                guard let self else { return }
                self.swipeTrigger.setEnabled(enabled)
                // Arm the suppressor only when the swipe is on, AX is trusted (an
                // active session tap can't be durably enabled while untrusted — it
                // would storm), and a multitouch device is actually present. The
                // persisted pref is re-applied by reinstallHotkeyTap on re-grant.
                self.updateSwipeSuppressor()
            }
            .store(in: &cancellables)
        Preferences.shared.$swipeReverseDirection
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reverse in self?.swipeTrigger.setReverseDirection(reverse) }
            .store(in: &cancellables)
        Preferences.shared.$swipeCommitOnRelease
            .receive(on: DispatchQueue.main)
            .sink { [weak self] commit in self?.swipeTrigger.setCommitOnRelease(commit) }
            .store(in: &cancellables)
        Preferences.shared.$swipeSensitivity
            .receive(on: DispatchQueue.main)
            .sink { [weak self] level in self?.swipeTrigger.setSensitivity(level) }
            .store(in: &cancellables)
        Preferences.shared.$swipeFingerCount
            .receive(on: DispatchQueue.main)
            .sink { [weak self] count in self?.swipeTrigger.setFingerCount(count) }
            .store(in: &cancellables)
        Preferences.shared.$swipeMode
            .receive(on: DispatchQueue.main)
            .sink { [weak self] mode in self?.swipeTrigger.setOneShot(mode != .openSwitcher) }
            .store(in: &cancellables)

        // Mouse scroll-to-switch: stepped by the hotkey tap (it sees scroll
        // events and can consume them); wire enable + direction live.
        hotkey.setScrollEnabled(Preferences.shared.scrollToSwitch)
        hotkey.setScrollReverse(Preferences.shared.scrollReverseDirection)
        Preferences.shared.$scrollToSwitch
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in self?.hotkey.setScrollEnabled(enabled) }
            .store(in: &cancellables)
        Preferences.shared.$scrollReverseDirection
            .receive(on: DispatchQueue.main)
            .sink { [weak self] reverse in self?.hotkey.setScrollReverse(reverse) }
            .store(in: &cancellables)

        // Click-outside-to-dismiss: the panel publishes its frame (in CGEvent
        // global coordinates) on every present/dismiss; the tap hit-tests an
        // outside click against it and swallows it to dismiss the switcher.
        panel.onFrameDidChange = { [weak self] frame in
            guard let self else { return }
            self.hotkey.setSwitcherFrame(frame, mirrors: frame == nil || self.mirrors.isEmpty
                ? [] : self.mirrors.compactMap { $0.panel.hitFrame })
        }
        hotkey.setClickOutsideDismiss(Preferences.shared.clickOutsideToDismiss)
        Preferences.shared.$clickOutsideToDismiss
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in self?.hotkey.setClickOutsideDismiss(enabled) }
            .store(in: &cancellables)

        // Both layout caches read the key from UserDefaults; @Published fires in willSet,
        // so receive(on:) defers the reload until didSet has written it.
        Preferences.shared.$alwaysUseEnglishKeyboard
            .dropFirst()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                KeyboardLayout.reload()
                self?.hotkey.loadKeyboardLayout()
            }
            .store(in: &cancellables)

        // h/j/k/l vim navigation: opt-in, mirrors bare arrow keys while the
        // switcher panel is on screen and search mode is inactive.
        hotkey.setVimNavigationEnabled(Preferences.shared.vimNavigationEnabled)
        Preferences.shared.$vimNavigationEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                self?.hotkey.setVimNavigationEnabled(enabled)
                RowLabels.setCustomMappings(Preferences.shared.quickJumpLettersByBundleID)
                self?.rebuildLabelsIfVisible()
            }
            .store(in: &cancellables)

        // Tap-Shift-to-step-backwards: gated in the tap's flagsChanged handler so
        // a user can require ⌘⇧Tab for reverse instead of a bare Shift tap (#45).
        hotkey.setShiftTapStepsBackward(Preferences.shared.shiftTapStepsBackward)
        Preferences.shared.$shiftTapStepsBackward
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in self?.hotkey.setShiftTapStepsBackward(enabled) }
            .store(in: &cancellables)

        // Hints can be a per-shortcut override, so the type-to-search flag re-pushes
        // wherever `effective` is set; fuzzy search re-pushes here.
        syncTypeToSearchEnabled()
        Preferences.shared.$fuzzySearchEnabled
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.syncTypeToSearchEnabled() }
            .store(in: &cancellables)

        // "Ignore shortcuts" exceptions: seed the suppression flag for the
        // current frontmost app and re-derive it when the exceptions change.
        updateTriggerSuppression()
        Preferences.shared.$appExceptions
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.updateTriggerSuppression() }
            .store(in: &cancellables)

        // Warm the item-view pool, glass layer and autolayout now (start() runs
        // only after AX trust, so this panel machinery is the only cold thing
        // left) rather than 0.5s later — a chord fired inside that first half
        // second otherwise pays the first-use NSVisualEffect/glass + autolayout
        // allocation spike synchronously on the show path. Deferred one run-loop
        // turn so start() returns first; the warm completes long before any chord.
        DispatchQueue.main.async { [weak self] in
            self?.prewarmPanel()
        }
    }

    /// Experimental: open or advance the switcher from a trackpad swipe — no
    /// held modifier. The panel is opened in sticky mode (`stickyOpen`), so a
    /// stray modifier release won't commit; the user commits with Return or a
    /// click, or dismisses with Esc, exactly like stay-open search.
    private func triggerFromGesture(delta: Int) {
        // In "switch Spaces" mode the swipe never opens the switcher — each step
        // jumps to the adjacent Space instead.
        if Preferences.shared.swipeMode == .switchSpaces {
            PrivateAPI.switchSpaceWrapping(rightward: delta > 0)
            return
        }
        // In "quick switch" mode the swipe never opens the switcher — each swipe
        // flips to the previously-used app like a quick ⌘Tab tap-and-release.
        if Preferences.shared.swipeMode == .quickSwitch {
            quickSwitchToPreviousApp()
            return
        }
        switch phase {
        case .visible:
            advanceLinearVisible(by: delta, wrap: true)
        case .primed:
            advance(by: delta, wrap: true)
        case .idle:
            mru.syncFrontmost()
            primedApps = AppCatalog.fastAppList(orderedBy: mru.order, regularApps: cache.regularApps(), windowedPids: cache.windowedPids())
            // No empty-list bail: with every app filtered out (e.g. a lone
            // windowless Finder under its when-no-windows exception, #112)
            // the panel still reveals into the #31 empty state.
            // Anchor on the global sort: this path never resolves per-shortcut
            // options, so `effective` is a stale snapshot here (#88).
            startPrimed(delta: delta, sort: Preferences.shared.sortOrder)
            primedByHeldChord = false
            switchSessionKind = .none
            phase = .primed
            reveal()
            // After reveal lands the panel in `.visible`, detach from any
            // modifier so releasing one never commits a gesture-opened switcher.
            // Guarded like openScoped: a reveal that didn't present must not
            // strand stickyOpen=true into the next session.
            if phase == .visible { stickyOpen = true }
        }
    }

    /// "Quick switch" swipe mode: one swipe acts like a quick ⌘Tab
    /// tap-and-release — flip to the previously-used app, no panel. Activating
    /// reorders the MRU, so the next swipe flips back: repeated swipes bounce
    /// between the two most recent apps exactly like double-tapping ⌘Tab.
    private func quickSwitchToPreviousApp() {
        mru.syncFrontmost()
        // order[0] is the current frontmost; order[1] is the previous app.
        guard mru.order.count >= 2 else { return }
        // Warm cache ONLY — a swipe must never trigger a synchronous
        // cross-process AppCatalog.snapshot(). Activating through the app's
        // front catalogued row (not a bare activateApp) makes the swipe jump
        // Spaces / exit full screen exactly like a quick ⌘⇥ tap, and lets a
        // narrowed Space scope skip apps whose windows all live on another
        // Space (#126). This path never resolves per-shortcut options, so it
        // filters by the global config, not `activeFilterConfig`.
        let rows = applyPerAppWindowMRU(cache.rows(orderedBy: mru.order))
        let targetPid: pid_t?
        if CatalogFilter.config().spaceScope == .allSpaces || !cache.hasCompletedFullScan {
            // All Spaces — plus the pre-first-scan window (boot/AX-regrant),
            // where "no rows" means "unknown", not "nothing on this Space".
            targetPid = mru.order[1]
        } else {
            let eligible = Set(rows.compactMap(\.pid))
            targetPid = mru.order.dropFirst().first { eligible.contains($0) }
        }
        guard let targetPid else { return }
        if let row = rows.first(where: { $0.pid == targetPid }) {
            mru.bump(targetPid)
            bumpWindowMRUIfPossible(for: row)
            Activator.activate(row) {}
        } else if let app = NSRunningApplication(processIdentifier: targetPid) {
            // A stale pid (app quit before its terminate notification landed)
            // just no-ops this swipe; the next MRU sync drops it.
            Activator.activateApp(app)
            mru.bump(targetPid)
        }
    }

    /// Derive the in-panel action-key map (#5) from the BetterShortcuts
    /// `panelActionKeys` bindings and push it to the tap. Only the *keycode* is
    /// used — the chord's modifier is irrelevant in-panel (⌘ is held the whole
    /// time the switcher is open), so e.g. a stored ⌘W matches the physical W
    /// while switching. Applies the per-profile keys (#5) of `activeTarget`, which
    /// is `.switchApps` on launch, while idle, and for the gesture-opened apps switcher.
    private func pushPanelKeyBindings() {
        let key = activeTarget.storageKey
        var map: [Int64: HotkeyTap.PanelActionKey] = [:]
        let pairs: [(BetterShortcuts.Name, HotkeyTap.PanelActionKey)] = [
            (.panelClose(for: key), .close),
            (.panelMinimize(for: key), .minimize),
            (.panelHide(for: key), .hide),
            (.panelQuit(for: key), .quit),
            (.panelFullscreen(for: key), .fullscreen),
            (.panelLeft(for: key), .left),
            (.panelRight(for: key), .right),
            (.panelUp(for: key), .up),
            (.panelDown(for: key), .down),
        ]
        for (name, action) in pairs {
            guard let shortcut = BetterShortcuts.getShortcut(for: name) else { continue }
            // First-wins on a keycode collision (a profile may bind two actions to
            // the same key). Matches the secure-input native-chord dedupe
            // (`computeNativeOverridePlan`), which is also first-wins.
            let keyCode = Int64(shortcut.carbonKeyCode)
            if map[keyCode] == nil { map[keyCode] = action }
        }
        // Search and tab-drill (#169) are pushed alongside but kept out of `map`:
        // the tap must match them in states that map never reaches (already
        // drilled, already searching, panel not yet revealed). A cleared recorder
        // yields `-1`, which disables the key. The tap checks these before the map,
        // so binding one onto a row action's keycode wins over that action.
        let special = HotkeyTap.SpecialPanelKeys(
            search: Self.panelKeyCode(.panelSearch(for: key)).map(Int64.init) ?? -1,
            tabDrill: Self.panelKeyCode(.panelTabDrill(for: key)).map(Int64.init) ?? -1
        )
        guard map != lastPanelKeyMap || special != lastSpecialPanelKeys else { return }
        lastPanelKeyMap = map
        lastSpecialPanelKeys = special
        hotkey.setPanelKeyBindings(map, special: special)
    }

    /// The bound keycode for an in-panel key, or `nil` when the user cleared the
    /// recorder — which disables that key everywhere it is consulted.
    private static func panelKeyCode(_ name: BetterShortcuts.Name) -> UInt32? {
        BetterShortcuts.getShortcut(for: name).map { UInt32($0.carbonKeyCode) }
    }

    /// Derive the window-management chord map (#7) from the BetterShortcuts
    /// `windowMgmt` bindings and push it to the tap. The tap matches these while
    /// the switcher is open (arranging the highlighted window); the same bindings
    /// also fire globally via `WindowManagement` when the switcher is closed.
    /// Command is dropped from the chord bits — the switcher holds ⌘, so a stored
    /// ⌃⌘← reads as ⌃← inside the panel. Re-derived on launch and on any change.
    private func pushWindowMgmtBindings() {
        var map: [Int: HotkeyTap.Event] = [:]
        var fullMap: [Int: HotkeyTap.Event] = [:]
        let pairs: [(BetterShortcuts.Name, HotkeyTap.Event)] = [
            (.windowTileLeft, .tileLeft),
            (.windowTileRight, .tileRight),
            (.windowTileTop, .tileTop),
            (.windowTileBottom, .tileBottom),
            (.windowTileTopLeft, .tileTopLeft),
            (.windowTileTopRight, .tileTopRight),
            (.windowTileBottomLeft, .tileBottomLeft),
            (.windowTileBottomRight, .tileBottomRight),
            (.windowMaximize, .maximizeWindow),
            (.windowCenter, .centerWindow),
            (.windowRestorePrevious, .restoreWindowFrame),
        ]
        for (name, event) in pairs {
            guard let shortcut = BetterShortcuts.getShortcut(for: name) else { continue }
            // `carbonModifiers` is a Carbon bitmask.
            let m = shortcut.carbonModifiers
            let keyCode = Int64(shortcut.carbonKeyCode)
            var bits = 0
            if m & controlKey != 0 { bits |= 1 }
            if m & optionKey != 0 { bits |= 2 }
            if m & shiftKey != 0 { bits |= 4 }
            // In-switcher map: ⌘ excluded (the switcher holds it). A chord that's
            // ⌘-only in-panel (no other modifier) would collide with a bare key.
            if bits != 0 {
                map[HotkeyTap.wmChordKey(keyCode: keyCode, modBits: bits)] = event
            }
            // Global (switcher-closed) map: keep the full chord, ⌘ included.
            var fullBits = bits
            if m & cmdKey != 0 { fullBits |= 8 }
            if fullBits != 0 {
                fullMap[HotkeyTap.wmFullChordKey(keyCode: keyCode, modBits: fullBits)] = event
            }
        }
        // BetterShortcuts is the single source of truth: `getShortcut` resolves
        // the user binding or the declared default (BetterShortcuts ≥ 0.1.2), so
        // these maps are always derived here rather than from any hardcoded
        // chord table in the tap.
        hotkey.setWindowMgmtBindings(map)
        hotkey.setWindowMgmtGlobalBindings(fullMap)
    }

    private func pushHotkeyConfig() {
        let app = Self.hotkeyTrigger(for: .switchApps)
        let window = Self.hotkeyTrigger(for: .switchWindows)
        // A disabled trigger pushes a nil key: the tap matches nothing for it and
        // ⌘Tab/⌘` falls through to the OS. The modifier is irrelevant then (the
        // tap gates the match on the key being present), so default it to empty.
        hotkey.updateConfig(HotkeyTap.Config(
            appModifier: app?.modifier ?? [],
            appKey: app?.key,
            windowModifier: window?.modifier ?? [],
            windowKey: window?.key
        ))
        syncNativeHotkeyOverride()
    }

    /// Drops a stale async fullscreen probe when the frontmost app (or the
    /// pref) changed while it was in flight.
    private var triggerSuppressionGen: UInt64 = 0
    /// The live "Ignore shortcuts" verdict for the user's frontmost app.
    private var triggerSuppressed = false

    /// Push the decision to both consumers. The tap stops swallowing the chord,
    /// and the override plan drops the Carbon switching chords — without the
    /// second half the survivor hot key catches the passed-through chord and
    /// opens the panel the rule just asked us to stay out of (#172).
    private func setTriggerSuppressed(_ value: Bool) {
        guard value != triggerSuppressed else { return }
        // While the panel is up we are frontmost ourselves — `panel.present()` took
        // focus, so any verdict computed now describes *us*, not the user's app, and
        // applying it would re-register the Carbon chords (which transiently disable
        // the tap) with ⌘ still held and weld the panel open (#16). Keeping the
        // pre-reveal verdict is right: it is the one for the app under the panel,
        // and closing restores that app, whose activation recomputes from scratch.
        guard phase == .idle else { return }
        triggerSuppressed = value
        // Chords first: the tap must not start passing the chord through while a
        // registered survivor hot key is still there to catch it (#172).
        syncNativeHotkeyOverride()
        hotkey.setSuppressTrigger(value)
        Log.hotkey.debug("trigger suppression \(value ? "on" : "off", privacy: .public)")
    }

    /// Recompute the current "Ignore shortcuts" decision for the frontmost app.
    /// Cheap and only runs on frontmost/Space/exception changes, so the
    /// per-keystroke path stays a single lock read.
    private func updateTriggerSuppression() {
        let front = NSWorkspace.shared.frontmostApplication
        triggerSuppressionGen &+= 1
        guard let bid = front?.bundleIdentifier else {
            setTriggerSuppressed(false)
            return
        }
        switch Preferences.shared.ignoreMode(for: bid) {
        case .never: setTriggerSuppressed(false)
        case .always: setTriggerSuppressed(true)
        case .whenFullscreen:
            // Cross-process AX read (up to 2 × 0.25 s against a wedged app) —
            // resolve off-main and apply late. The tap tolerates a few-ms-late
            // suppression flip; the main thread cannot tolerate the stall on
            // every app activation and Space change. Until the result lands,
            // the previous suppression state stays in effect.
            let pid = front?.pid ?? -1
            let gen = triggerSuppressionGen
            DispatchQueue.global(qos: .userInteractive).async {
                let fullscreen = Self.focusedWindowIsFullscreen(pid: pid)
                DispatchQueue.main.async { [weak self] in
                    guard let self, gen == self.triggerSuppressionGen else { return }
                    self.setTriggerSuppressed(fullscreen)
                }
            }
        }
    }

    /// Whether the app's focused window is full screen, via the same AX
    /// `AXFullScreen` attribute the window scan reads. A short messaging timeout
    /// keeps a wedged app from stalling the main thread; any failure (no focused
    /// window, attribute absent, timeout) reads as "not full screen".
    nonisolated private static func focusedWindowIsFullscreen(pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        let appElement = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appElement, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let windowValue = focused,
              CFGetTypeID(windowValue) == AXUIElementGetTypeID() else { return false }
        let window = windowValue as! AXUIElement
        // AX messaging timeouts are per-element — clamp the window element too,
        // or this read falls back to the ~6s global default.
        AXUIElementSetMessagingTimeout(window, 0.25)
        var fullscreen: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &fullscreen) == .success else { return false }
        return (fullscreen as? Bool) ?? false
    }

    /// React to a Secure Event Input transition surfaced by `secureInputMonitor`:
    /// re-derive and apply the native-shortcut override for the new state.
    private func handleSecureInputChange(_ active: Bool) {
        guard active != secureInputActive else { return }
        secureInputActive = active
        // While the panel is CLOSED the native-override plan does NOT depend on
        // secure input — the in-panel parity Carbon chords exist only while a panel
        // is open. So a secure-input flap while idle must not recompute/reapply the
        // override: a flapping secure-input source (observed pulsing ~1×/s) was
        // driving syncNativeHotkeyOverride → carbonTrigger.update(), which
        // UNREGISTERS + RE-REGISTERS every global Carbon hotkey on each flap. That
        // ~1 Hz WindowServer churn was disabling the CGEvent tap (the issue #16
        // storm → missed ⌘-release → stranded panel → ⌘W/⌘Q swallowed). The flag is
        // kept current above; the panel's open edge re-syncs the override from it.
        guard phase != .idle else { return }
        // A secure-input flip while a panel IS open changes which poller owns
        // ⌘-release detection (HoldModifierMonitor under secure input), so re-sync.
        syncNativeHotkeyOverride()
        syncVisibleReleaseBackstop()
        // On the SEI→OFF edge a ⌘-release dropped during the just-ended deaf window
        // can leave a held-chord panel welded with flagsState latched ⌘-held. Stamp
        // the edge so the no-interaction force-close covers the bounded latch window
        // (`shouldForceCloseStrandedVisible`), and run one recovery pass now instead
        // of waiting up to a 0.2s tick for the next backstop fire (issue #16).
        if !active {
            lastSecureInputClearedAt = Date()
            visibleReleaseBackstopFired()
        }
    }

    /// Re-derive the secure-input Carbon chords after an in-panel mode change
    /// (search on/off, drill on/off): the letter keys switch between letter-jump
    /// and search input, and the arrows between selection and tab stepping. A
    /// no-op outside secure input or with the panel closed.
    private func resyncSecureInputChords() {
        if secureInputActive && phase != .idle { syncNativeHotkeyOverride() }
    }

    /// Re-derive and apply the native-shortcut override (symbolic-hotkey disable +
    /// Carbon registration). The decision is pure — see `computeNativeOverridePlan`.
    /// Re-run whenever an input changes: trigger remap (`pushHotkeyConfig`),
    /// secure-input transition, or panel open/close while secure input is active.
    private func syncNativeHotkeyOverride() {
        // Restore escape hatch active: keep native ⌘Tab enabled and drop all our
        // Carbon chords until the next launch. The tap still opens our switcher
        // under normal input.
        if nativeOverrideSuspended {
            if holdMonitorRunning {
                holdMonitor.stop()
                holdMonitorRunning = false
            }
            applyOverridePlan(NativeOverridePlan(symbolicKeysToDisable: [], carbonChords: []))
            return
        }
        // `nil` = the user cleared that shortcut, so the trigger is disabled and
        // reserves no native chord (the plan drops its symbolic disable + chords).
        let app = Self.carbonTrigger(for: .switchApps)
        let window = Self.carbonTrigger(for: .switchWindows)
        let spec = TriggerSpec(
            appEnabled: app != nil,
            appKeyCode: app?.keyCode ?? 0,
            appCarbonModifiers: app?.carbonModifiers ?? 0,
            appIsCommandOnly: app?.isCommandOnly ?? false,
            windowEnabled: window != nil,
            windowKeyCode: window?.keyCode ?? 0,
            windowCarbonModifiers: window?.carbonModifiers ?? 0,
            windowIsCommandOnly: window?.isCommandOnly ?? false
        )
        let panelOpen = phase != .idle
        // Under Secure Event Input no modifier-release event reaches the tap, so
        // poll the modifier that opened this panel. Scoped shortcuts carry their
        // own mask; core shortcuts keep the existing app-first fallback.
        let monitoredHoldMask = scopedHoldModifierMask
            ?? app.map { Self.holdMask(for: $0.carbonModifiers) }
            ?? window.map { Self.holdMask(for: $0.carbonModifiers) }
        if secureInputActive && panelOpen, let monitoredHoldMask {
            if !holdMonitorRunning {
                holdMonitor.start(mask: monitoredHoldMask, assumeHeld: true)
                holdMonitorRunning = true
            }
        } else if holdMonitorRunning {
            holdMonitor.stop()
            holdMonitorRunning = false
        }
        let plan = computeNativeOverridePlan(
            trigger: spec,
            secureInputActive: secureInputActive,
            triggerSuppressed: triggerSuppressed,
            panelOpen: panelOpen,
            holdModifierDown: holdMonitor.isHeld,
            searchActive: searchActive,
            tabDrillActive: tabDrillActive,
            panelActions: actionsYieldingToQuickJump(panelActionSpecs(), letters: activeQuickJumpLetters) {
                KeyboardLayout.jumpCharacter(for: $0)
            },
            vimNavigationEnabled: Preferences.shared.vimNavigationEnabled,
            searchKeyCode: Self.panelKeyCode(.panelSearch(for: activeTarget.storageKey)),
            tabDrillKeyCode: Self.panelKeyCode(.panelTabDrill(for: activeTarget.storageKey))
        )
        applyOverridePlan(plan)
    }

    /// The rebindable in-panel action keys (W/M/H/Q/F, custom arrows), in the pure plan's terms.
    /// Same source as `pushPanelKeyBindings` — only the keycode matters in-panel.
    private func panelActionSpecs() -> [PanelActionSpec] {
        let key = activeTarget.storageKey
        let pairs: [(BetterShortcuts.Name, ChordSpec.Kind)] = [
            (.panelClose(for: key), .close),
            (.panelMinimize(for: key), .minimize),
            (.panelHide(for: key), .hide),
            (.panelQuit(for: key), .quit),
            (.panelFullscreen(for: key), .fullscreen),
            (.panelLeft(for: key), .navLeft),
            (.panelRight(for: key), .navRight),
            (.panelUp(for: key), .navUp),
            (.panelDown(for: key), .navDown),
        ]
        var specs: [PanelActionSpec] = []
        for (name, action) in pairs {
            guard let shortcut = BetterShortcuts.getShortcut(for: name) else { continue }
            specs.append(PanelActionSpec(keyCode: UInt32(shortcut.carbonKeyCode), action: action))
        }
        return specs
    }

    /// The `CGEventFlags` mask for the trigger's primary hold modifier, used by
    /// the poller to detect its release.
    private static func holdMask(for carbonModifiers: UInt32) -> CGEventFlags {
        if carbonModifiers & UInt32(cmdKey) != 0 { return .maskCommand }
        if carbonModifiers & UInt32(optionKey) != 0 { return .maskAlternate }
        if carbonModifiers & UInt32(controlKey) != 0 { return .maskControl }
        return .maskCommand
    }

    nonisolated static func activeModifierReleased(
        flags: CGEventFlags,
        mask: CGEventFlags
    ) -> Bool {
        !HoldModifierMonitor.holdState(flags: flags, mask: mask)
    }

    /// Pure: by the time the main thread reached `.primed` (where `switchingFlag`
    /// is set), was the hold-modifier release already missed? True when neither
    /// trigger's hold modifier is down in `flags`. On a very fast ⌘⇥ tap the ⌘-up
    /// `flagsChanged` can reach the tap
    /// thread *before* the main thread set `switchingFlag` (the tap gates
    /// `.releaseCmd` on `isSwitchingNow()`), so the release is dropped and the panel
    /// would open with nothing left to dismiss it. Re-reading the live modifier
    /// state on the main thread recovers that dropped release; this isolates the
    /// decision so it stays unit-testable.
    /// A `nil` mask is a disabled trigger (the user cleared that shortcut): it
    /// contributes nothing and never counts as held — otherwise a phantom mask
    /// would let an incidentally-held modifier mask a real release.
    nonisolated static func releaseAlreadyMissed(flags: CGEventFlags, appMask: CGEventFlags?, windowMask: CGEventFlags?) -> Bool {
        let appHeld = appMask.map { HoldModifierMonitor.holdState(flags: flags, mask: $0) } ?? false
        let windowHeld = windowMask.map { HoldModifierMonitor.holdState(flags: flags, mask: $0) } ?? false
        return !(appHeld || windowHeld)
    }

    /// Pure: another app's HID tap can swallow ⌘-down, so the session reads it up while held; HID still has it.
    /// Under secure input only the session state counts, as issue #16 was tuned on it.
    nonisolated static func holdFlags(
        session: CGEventFlags,
        hid: CGEventFlags,
        secureInputActive: Bool
    ) -> CGEventFlags {
        secureInputActive ? session : session.union(hid)
    }

    /// Pure: the whole missed-release decision over the live reads, so the HID merge stays testable.
    nonisolated static func holdReleaseMissed(
        session: CGEventFlags,
        hid: CGEventFlags,
        secureInputActive: Bool,
        liveTriggerHeld: Bool,
        scopedMask: CGEventFlags?,
        appMask: CGEventFlags?,
        windowMask: CGEventFlags?
    ) -> Bool {
        let flags = holdFlags(session: session, hid: hid, secureInputActive: secureInputActive)
        if let scopedMask {
            return activeModifierReleased(flags: flags, mask: scopedMask)
        }
        // With secure input OFF the tap sees real key/flag events, so its last live
        // hold state is truthful — unlike `CGEventSource.flagsState`, which can latch
        // ⌘-held across a secure-input flap (issue #16). Prefer it: a "released"
        // reading recovers a weld the lying flagsState would hide, and the tap only
        // reports released after a genuine ⌘-up, so it can't yank a real hold. Stale
        // while the tap is deaf under secure input, so trust it only when SEI is off.
        if !secureInputActive && !liveTriggerHeld {
            return true
        }
        return releaseAlreadyMissed(flags: flags, appMask: appMask, windowMask: windowMask)
    }

    /// Pure: should the `.visible` release-to-commit liveness backstop
    /// (`visibleReleaseBackstop`) be armed? Only when a panel is actually on
    /// screen (`.visible`) for a held-chord keyboard open (`primedByHeldChord` —
    /// false for gesture opens, which don't commit on release) under NORMAL
    /// input, AND releasing the hold modifier would still commit something: i.e.
    /// not parked sticky/stay-open (`stickyOpen`) UNLESS drilled into a tab strip
    /// (the drill commits the highlighted tab on release even though it forces
    /// `stickyOpen` true). Secure Event Input is excluded because
    /// `HoldModifierMonitor` already polls the release there — running both would
    /// double-poll. Isolated so the arming matrix stays unit-testable.
    nonisolated static func shouldArmVisibleReleaseBackstop(
        phase: Phase,
        primedByHeldChord: Bool,
        stickyOpen: Bool,
        tabDrillActive: Bool,
        secureInputActive: Bool
    ) -> Bool {
        // NOTE: secure input is deliberately NOT excluded. Under Secure Event Input
        // the release is supposed to be caught by HoldModifierMonitor, but that
        // poll reads the SAME CGEventSource.flagsState that can stick reporting
        // ⌘-held (issue #16) — so the backstop must also run there to drive the
        // flagsState-independent no-interaction force-close. `secureInputActive`
        // is kept as a parameter for the unit matrix and future use.
        _ = secureInputActive
        return phase == .visible && primedByHeldChord && (!stickyOpen || tabDrillActive)
    }

    /// Pure: should a chord release that lands while still `.primed` (before the
    /// panel is on screen) reveal + park the panel instead of committing (#91)?
    /// Shortcuts mapped to mouse buttons/gestures synthesize a quick
    /// press+release, so the release always lands pre-visible. The AND is
    /// deliberate — the quick-tap instant flip is protected shipped behavior
    /// (#77/0e61378), so parking a pre-visible release requires BOTH opt-ins.
    /// Isolated so the gate stays unit-testable.
    nonisolated static func quickReleaseParks(
        stayOpenOnRelease: Bool,
        stayOpenOnQuickTap: Bool
    ) -> Bool {
        stayOpenOnRelease && stayOpenOnQuickTap
    }

    /// `quickReleaseParks` over the firing shortcut's resolved settings — one
    /// bool read on the release edge, nothing else.
    private var quickReleaseParksSticky: Bool {
        Self.quickReleaseParks(
            stayOpenOnRelease: effective.stayOpenOnRelease,
            stayOpenOnQuickTap: effective.stayOpenOnQuickTap
        )
    }

    /// Pure: on a backstop tick, should an idle `.visible` panel be force-closed?
    /// Fires while `CGEventSource.flagsState` can stick reporting ⌘-held — the sole
    /// state where the no-interaction ceiling is the only flagsState-independent way
    /// out of a welded-open panel (issue #16). That is true not only WHILE Secure
    /// Event Input is active (HoldModifierMonitor polls the same lying state), but
    /// also for a bounded window AFTER an SEI flap clears: a ⌘-release dropped during
    /// the deaf window can leave the latch set past the SEI→OFF edge, and the
    /// SEI-gated force-close alone would never reach it (`withinPostSecureWindow`).
    /// Under NORMAL input with no recent flap, the session ∪ HID state (`holdFlags`)
    /// is authoritative: a missed ⌘-release is recovered by the fast path within one
    /// tick, so a panel still on
    /// screen means ⌘ is genuinely held — never force-close it out from under a user
    /// holding ⌘ and reading the panel without steering it. Isolated so the gate
    /// stays unit-testable.
    nonisolated static func shouldForceCloseStrandedVisible(
        secureInputActive: Bool,
        withinPostSecureWindow: Bool,
        idle: TimeInterval
    ) -> Bool {
        (secureInputActive || withinPostSecureWindow) && idle > visibleStrandCeiling
    }

    /// Pure: may `reveal()` skip presenting and commit the primed pick outright
    /// because the hold modifier already came up? Only for a core ⌘Tab chord open.
    /// Gesture sessions hold no modifier, so the live flags read would always look
    /// like a missed release. Scoped profile opens (#130) are excluded because
    /// `commit()`'s primed branch resolves the pick from the UNSCOPED primed app
    /// list at index 0 — the frontmost app — so committing there re-activates what
    /// the user is already on and reads as a dead hotkey. They present instead and
    /// let the visible release backstop commit the real, scope-filtered row.
    /// With quick-tap stay-open (#91) a release parks the panel rather than
    /// committing, so the post-present rescue owns it.
    nonisolated static func shouldCommitPrimedOnMissedRelease(
        primedByHeldChord: Bool,
        scopedChord: Bool,
        quickReleaseParksSticky: Bool
    ) -> Bool {
        primedByHeldChord && !scopedChord && !quickReleaseParksSticky
    }

    /// Live check of `holdReleaseMissed`: session state, plus the HID state outside secure input.
    private func holdReleaseAlreadyMissed() -> Bool {
        // A disabled trigger (nil) contributes no mask, so it never counts as held.
        let appTrigger = Self.carbonTrigger(for: .switchApps)
        let windowTrigger = Self.carbonTrigger(for: .switchWindows)
        return Self.holdReleaseMissed(
            session: CGEventSource.flagsState(.combinedSessionState),
            hid: CGEventSource.flagsState(.hidSystemState),
            secureInputActive: secureInputActive,
            liveTriggerHeld: hotkey.liveTriggerHoldHeld(),
            scopedMask: scopedHoldModifierMask,
            appMask: appTrigger.map { Self.holdMask(for: $0.carbonModifiers) },
            windowMask: windowTrigger.map { Self.holdMask(for: $0.carbonModifiers) }
        )
    }

    private func applyOverridePlan(_ plan: NativeOverridePlan) {
        let toDisable = plan.symbolicKeysToDisable.compactMap { PrivateAPI.SymbolicHotKey(rawValue: $0) }
        // Disable the symbolic hotkeys *before* registering: macOS reserves ⌘Tab
        // while its symbolic hotkey is enabled, so RegisterEventHotKey would fail.
        // Re-enable anything we previously disabled that's no longer in the set.
        if toDisable != disabledSymbolicKeys {
            let reEnable = disabledSymbolicKeys.filter { !toDisable.contains($0) }
            PrivateAPI.setNativeCommandTabEnabled(true, reEnable)
            PrivateAPI.setNativeCommandTabEnabled(false, toDisable)
            disabledSymbolicKeys = toDisable
            persistDisabledSymbolicKeys(toDisable)
        }
        // Change-guard: `carbonTrigger.update` unregisters + re-registers the whole
        // chord set and transiently disables the CGEvent tap, so skip it when the
        // plan's chords are unchanged. `ChordSpec` is `Equatable`, so this is a
        // cheap value compare with no WindowServer IPC. Collapsing the per-flap /
        // per-⌘ churn here removes both the repeating 6-retry log and the
        // self-inflicted tap-disable that drops the ⌘-up and welds the panel (#16).
        guard plan.carbonChords != lastAppliedChords else { return }
        lastAppliedChords = plan.carbonChords
        carbonTrigger.update(plan.carbonChords.map { spec in
            CarbonHotkeyTrigger.Chord(
                keyCode: spec.keyCode,
                modifiers: spec.modifiers,
                event: Self.event(for: spec.kind, keyCode: spec.keyCode)
            )
        })
    }

    private static func event(for kind: ChordSpec.Kind, keyCode: UInt32) -> HotkeyTap.Event {
        switch kind {
        case .nextApp: return .nextApp
        case .prevApp: return .prevApp
        case .nextWindow: return .nextWindow
        case .prevWindow: return .prevWindow
        case .navUp: return .prevRow
        case .navDown: return .nextRow
        case .navLeft: return .spatialLeft
        case .navRight: return .spatialRight
        case .commit: return .commit
        case .escape: return .escape
        case .toggleSearch: return .toggleSearch
        case .searchBackspace: return .searchBackspace
        case .enterTabDrill: return .enterTabDrill
        case .exitTabDrill: return .exitTabDrill
        case .tabPrev: return .tabPrev
        case .tabNext: return .tabNext
        case .commitTab: return .commitTab
        // The pure plan has no layout context, so it tags character chords by
        // keycode; resolve to a character at dispatch (`handle(_:)`).
        case .letterJump: return .letterInputKey(keyCode)
        case .searchChar: return .searchInputKey(keyCode)
        case .close: return .closeWindow
        case .minimize: return .minimizeWindow
        case .hide: return .hideApp
        case .quit: return .quitApp
        case .fullscreen: return .fullscreen
        }
    }

    /// Tear down OS-level state that outlives the process: re-enable the native
    /// symbolic hotkeys we suppressed (the disable persists after quit) and drop
    /// the Carbon hot keys. Call from `applicationWillTerminate`.
    /// Re-arm the CGEvent tap after Accessibility was revoked and re-granted at
    /// runtime. The revoked tap is dead — the system tears it down — so drop it
    /// and create a fresh one. Trigger config, panel keymaps and the Carbon
    /// fallback already live on the instance, so nothing else needs re-pushing.
    func reinstallHotkeyTap() {
        // A re-grant ENDS the revoke episode — clear the latch here, NOT on install
        // success: if this install fails into the retry chain, the latch must
        // already be open so a fresh revoke during the retry window still tears the
        // tap down and restores native ⌘Tab (else: dead switcher).
        accessibilityRevoked = false
        configureDockPreviews(Preferences.shared.dockPreviews)
        // A re-grant is an authoritative recovery boundary: cancel any pending
        // storm/boot retry so it can't fire after this and double-install.
        hotkeyTapRetryWork?.cancel()
        hotkeyTapRetryWork = nil
        swipeSuppressorReArmWork?.cancel()
        swipeSuppressorReArmWork = nil
        swipeSuppressorReArmRetries = 0
        hotkey.uninstall()
        // Re-arm the space-swipe suppressor too (torn down on revoke), gated on
        // the swipe pref, AX trust, and a present multitouch device so it only
        // comes back if there's actually a gesture to suppress.
        updateSwipeSuppressor()
        if hotkey.install() {
            hotkeyTapRetries = 0
            tapStormRecovering = false
            Log.switcher.log("CGEventTap re-armed after Accessibility re-grant")
        } else {
            Log.switcher.error("CGEventTap re-arm failed after Accessibility re-grant; retrying")
            scheduleHotkeyTapRetry()
        }
    }

    /// Accessibility was revoked at runtime (surfaced by `AppDelegate`). The
    /// CGEvent tap is now dead and every `Activator` AX raise will fail, so the
    /// switcher can't act — yet the native symbolic ⌘Tab we disabled persists
    /// independently of AX, which would leave the user with NO working ⌘Tab at
    /// all. Re-enable it (the WindowServer IPC needs no AX) so macOS's own
    /// switcher works until trust returns; `reassertNativeOverrideAfterRegrant()`
    /// re-disables it once AX is back.
    func handleAccessibilityRevoked() {
        // Collapse concurrent tap callbacks to one teardown per revoke episode
        // (`reinstallHotkeyTap` clears this latch on re-grant).
        guard !accessibilityRevoked else { return }
        accessibilityRevoked = true
        configureDockPreviews(false)
        // Revoke is an authoritative recovery boundary: kill any in-flight tap
        // install retry and reset its budget so a stale retry can't resurrect a
        // tap mid-revoke or double-install after the next re-grant, and so a
        // future storm (post re-grant) starts with a clean retry budget.
        hotkeyTapRetryWork?.cancel()
        hotkeyTapRetryWork = nil
        hotkeyTapRetries = 0
        tapStormRecovering = false
        swipeSuppressorReArmWork?.cancel()
        swipeSuppressorReArmWork = nil
        swipeSuppressorReArmRetries = 0
        // If the switcher panel is on-screen when AX is revoked, the dead tap can
        // no longer deliver its dismissal keys (Cmd-release / commit / Esc), so the
        // panel would be stranded with no input path and the re-armed tap would
        // later start out of phase with the controller. Force the UI to idle first
        // — `cancel()` needs no AX and no live tap: it pushes the idle flags onto
        // the (still-present) hotkey instance and dismisses the panel.
        if phase != .idle { cancel() }
        // Tear down the now-useless CGEvent tap. An active session tap whose
        // process is no longer AX-trusted cannot be durably re-enabled — the
        // WindowServer keeps disabling it — so leaving it installed lets its
        // re-enable path storm and freeze all system input. `reinstallHotkeyTap()`
        // re-arms it on re-grant; the Carbon + native symbolic ⌘Tab cover the
        // trigger meanwhile.
        hotkey.uninstall()
        // The space-swipe suppressor is a SECOND active session tap with the same
        // failure mode — left installed it storms on revoke and freezes the whole
        // system too. Tear it down here; `reinstallHotkeyTap()` re-arms it (gated
        // on the swipe pref) once Accessibility returns.
        spaceSwipeSuppressor.setEnabled(false)
        let toReEnable: [PrivateAPI.SymbolicHotKey] = disabledSymbolicKeys.isEmpty
            ? [.commandTab, .commandShiftTab, .commandKeyAboveTab]
            : disabledSymbolicKeys
        PrivateAPI.setNativeCommandTabEnabled(true, toReEnable)
        disabledSymbolicKeys = []
        persistDisabledSymbolicKeys([])
        onAccessibilityRevoked()
    }

    /// Re-reads RowLabels' letter settings into the open panel, so a settings edit lands at once.
    private func rebuildLabelsIfVisible() {
        guard phase == .visible else { return }
        baseLabelsCache = nil
        refreshDisplay()
    }

    /// The tap signalled a re-enable storm (the WindowServer keeps disabling it).
    /// Runs on main. Tear the tap down so its thread stops spinning in
    /// WindowServer IPC, then either leave it down (Accessibility revoked — the
    /// waiter re-arms on re-grant) or re-arm it on a backoff (a transient
    /// WindowServer / timeout storm with AX still granted).
    private func handleTapDisabledStorm() {
        guard !tapStormRecovering else { return }
        tapStormRecovering = true
        if AccessibilityCheck.isTrusted {
            Log.switcher.error("CGEventTap storm with Accessibility trusted — re-arming on backoff")
            hotkey.uninstall()
            scheduleHotkeyTapRetry()
        } else {
            Log.switcher.error("CGEventTap storm — Accessibility revoked; tap torn down, native ⌘Tab restored")
            // Restores the native symbolic ⌘Tab and tears the tap down (it calls
            // `hotkey.uninstall()`), so the user keeps a working switcher and the
            // storm cannot resume. The waiter re-arms our tap on re-grant.
            handleAccessibilityRevoked()
        }
    }

    /// Arm the space-swipe suppressor only when there's actually a swipe gesture
    /// to suppress: the experimental swipe is on AND `SwipeTrigger` registered a
    /// callback on a live multitouch device. With no trackpad (Mac with only a
    /// mouse) `SwipeTrigger.install()` registers nothing, so there is no gesture
    /// to take over — installing the suppressor tap would only spend energy (and
    /// risk a storm).
    private func updateSwipeSuppressor() {
        let shouldArm = Preferences.shared.experimentalSwipeTrigger
            && AccessibilityCheck.isTrusted
            && swipeTrigger.isInstalled
        spaceSwipeSuppressor.setEnabled(shouldArm)
    }

    /// The space-swipe suppressor tap signalled a re-enable storm. Runs on main.
    /// The tap is non-essential, so just tear it down (its thread stops spinning
    /// in WindowServer IPC). It re-arms on Accessibility re-grant via
    /// `reinstallHotkeyTap()`, gated on the swipe pref. Idempotent — safe to call
    /// from several storm callbacks queued before the first teardown lands.
    private func handleSwipeSuppressorStorm() {
        Log.switcher.error("Space-swipe suppressor tap storm — tearing it down")
        spaceSwipeSuppressor.setEnabled(false)
        // Asymmetry fix: if AX is still trusted this is a TRANSIENT storm, not a
        // revoke (the suppressor's own !isTrusted bail handles revoke). Re-arm on
        // a bounded backoff so a transient storm doesn't silently kill swipe
        // suppression for the rest of the run. Capped to avoid teardown/re-arm
        // thrash on a persistent storm; the cap resets on the next AX re-grant.
        // Gated on the swipe pref so it never resurrects a disabled feature.
        guard AccessibilityCheck.isTrusted else {
            handleAccessibilityRevoked()
            return
        }
        guard Preferences.shared.experimentalSwipeTrigger,
              swipeSuppressorReArmRetries < Self.maxSwipeSuppressorReArms else { return }
        swipeSuppressorReArmRetries += 1
        swipeSuppressorReArmWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.swipeSuppressorReArmWork = nil
            // updateSwipeSuppressor re-checks pref + AX trust + device presence and
            // only arms when all hold (no-op teardown otherwise).
            self.updateSwipeSuppressor()
        }
        swipeSuppressorReArmWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    /// Accessibility was re-granted at runtime. After `reinstallHotkeyTap()`
    /// re-arms the tap, re-assert the native-shortcut override dropped on revoke
    /// so the always-armed symbolic-⌘Tab suppression is restored. Respects an
    /// active Privacy-pane "Restore" suspension (no-op while suspended).
    func reassertNativeOverrideAfterRegrant() {
        syncNativeHotkeyOverride()
    }

    /// Retry a failed `hotkey.install()` on a short backoff. The work is held in
    /// `hotkeyTapRetryWork` so a revoke / re-grant can cancel it, the closure
    /// bails if AX dropped meanwhile, and `HotkeyTap.install()` is itself
    /// idempotent — three independent guards against a stale retry installing a
    /// second tap over a live one. Gives up after `maxHotkeyTapRetries` (resetting
    /// the recovery state so a future storm can retry); the Carbon fallback keeps
    /// the trigger working regardless, and a later Accessibility re-grant re-arms
    /// via the waiter.
    private func scheduleHotkeyTapRetry() {
        guard hotkeyTapRetries < Self.maxHotkeyTapRetries else {
            Log.switcher.error("CGEventTap still failing after \(Self.maxHotkeyTapRetries) retries; relying on the Carbon fallback")
            // Recovery is no longer in flight: clear the storm guard and reset the
            // budget so a FUTURE storm can re-attempt recovery. Without this,
            // `tapStormRecovering` sticks true forever and every later storm is a
            // permanent no-op while AX stays trusted (the waiter only re-arms on an
            // untrusted→trusted transition, which never fires if AX never dropped).
            tapStormRecovering = false
            hotkeyTapRetries = 0
            hotkeyTapRetryWork = nil
            return
        }
        hotkeyTapRetries += 1
        let attempt = hotkeyTapRetries
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hotkeyTapRetryWork = nil
            // AX revoked while this retry was pending? Stop the chain — the waiter's
            // re-grant path (`reinstallHotkeyTap`) is the correct re-arm trigger and
            // resets the budget itself. Prevents installing an active tap while
            // untrusted (which would only storm).
            guard AccessibilityCheck.isTrusted else {
                self.hotkeyTapRetries = 0
                self.tapStormRecovering = false
                self.handleAccessibilityRevoked()
                return
            }
            if self.hotkey.install() {
                self.hotkeyTapRetries = 0
                self.tapStormRecovering = false
                self.accessibilityRevoked = false
                // A shared-WindowServer storm takes BOTH session taps down
                // together, but only the hotkey tap has a retry — re-arm the
                // suppressor alongside on success, gated on the swipe pref, AX
                // trust, and a present multitouch device.
                self.swipeSuppressorReArmRetries = 0
                self.updateSwipeSuppressor()
                Log.switcher.log("CGEventTap installed on retry \(attempt)")
            } else {
                self.scheduleHotkeyTapRetry()
            }
        }
        hotkeyTapRetryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    private func syncSpaceShortcuts() {
        SpacePanel.install { [weak self] in
            guard let self, phase == .idle, AccessibilityCheck.isTrusted else { return nil }
            return cache
        }
    }

    func shutdown() {
        SpacePanel.uninstall()
        guard !didShutdown else { return }
        didShutdown = true

        // Invalidate delayed recovery/install work before tearing down the taps;
        // otherwise a queued retry can resurrect a fresh tap during shutdown.
        hotkeyTapRetryWork?.cancel()
        hotkeyTapRetryWork = nil
        swipeSuppressorReArmWork?.cancel()
        swipeSuppressorReArmWork = nil

        revealTimer?.invalidate()
        revealTimer = nil
        primedWatchdog?.invalidate()
        primedWatchdog = nil
        visibleReleaseBackstop?.invalidate()
        visibleReleaseBackstop = nil
        letterBufferTimer?.invalidate()
        letterBufferTimer = nil
        tabPrefetchTimer?.invalidate()
        tabPrefetchTimer = nil

        secureInputMonitor.stop()
        holdMonitor.stop()
        holdMonitorRunning = false
        dockBadgeObserver.stop()
        tabFocusObserver.setEnabled(false)
        configureDockPreviews(false)
        cache.stop()
        mru.stop()
        windowMRU.stop()
        swipeTrigger.setEnabled(false)
        spaceSwipeSuppressor.setEnabled(false)
        hotkey.setSwitching(false)
        hotkey.setPanelPresented(false)
        hotkey.setModifierHeldPanel(false)
        hotkey.uninstall()
        carbonTrigger.uninstall()
        // `uninstall` drops every registration; clear the change-guard cache so an
        // identical plan re-registers if the controller is ever re-applied.
        lastAppliedChords = []

        revealGeneration &+= 1
        focusedWindowCaptureGen &+= 1
        _phase = .idle
        cache.setPanelVisible(false)
        dismissPanels()
        rows.removeAll()
        baseRows.removeAll()
        primedApps.removeAll()
        tabPrefetchCache.removeAll()
        tabPrefetchInFlight.removeAll()
        browserTabsFetchInFlight.removeAll()
        focusSync = FocusSyncCoalescer()
        focusSyncTokens.removeAll()
        clearFocusedWindowCapture()
        openTargetScreen = nil
        prefetchedTarget = nil
        visibleSince = nil
        previousFrontmostApp = nil

        cancellables.removeAll()
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        notificationObservers.removeAll()
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers.removeAll()

        if !disabledSymbolicKeys.isEmpty {
            PrivateAPI.setNativeCommandTabEnabled(true, disabledSymbolicKeys)
            disabledSymbolicKeys = []
        }
        persistDisabledSymbolicKeys([])
    }

    nonisolated deinit {
        tearDownOnMainActor { shutdown() }
    }

    /// User-invoked recovery (Privacy pane "Restore macOS keyboard shortcuts").
    /// The native override is always-armed (the symbolic ⌘Tab is disabled the
    /// whole time the app runs, so our switcher wins the instant the tap goes deaf
    /// under Secure Event Input). A re-enable alone would be undone immediately by
    /// the next resync, so this *suspends* the override until the next launch:
    /// force-enable *every* native symbolic hotkey we could have disabled
    /// (regardless of the tracked `disabledSymbolicKeys` set, which can drift if a
    /// prior run exited uncleanly), then resync — which, suspended, drops all our
    /// Carbon chords and leaves the system's ⌘Tab alone. The user's native ⌘Tab
    /// stays back until they relaunch BetterCmdTab (the suspension is in-memory).
    private func restoreNativeShortcutsThenResync() {
        nativeOverrideSuspended = true
        PrivateAPI.setNativeCommandTabEnabled(true, [.commandTab, .commandShiftTab, .commandKeyAboveTab])
        disabledSymbolicKeys = []
        persistDisabledSymbolicKeys([])
        syncNativeHotkeyOverride()
    }

    /// Mirror the disabled symbolic-hotkey set into both the crash-restore guard
    /// (signal/atexit) and UserDefaults (next-launch self-heal).
    private func persistDisabledSymbolicKeys(_ keys: [PrivateAPI.SymbolicHotKey]) {
        let raw = keys.map(\.rawValue)
        SymbolicHotkeyGuard.setDisabled(raw)
        let defaults = UserDefaults.standard
        if raw.isEmpty {
            defaults.removeObject(forKey: Self.persistedDisabledKey)
        } else {
            // Store as `[Int]` — `[Int32]` does not round-trip cleanly through
            // UserDefaults' NSNumber bridging.
            defaults.set(raw.map(Int.init), forKey: Self.persistedDisabledKey)
        }
    }

    /// Re-enable any symbolic hotkeys a previous run disabled but never restored
    /// (crash / SIGKILL / power loss). Called from
    /// `AppDelegate.applicationDidFinishLaunching` — BEFORE the Accessibility-gated
    /// controller boot — because the WindowServer IPC it uses needs no
    /// Accessibility: a crash-then-revoke must still restore the user's native
    /// ⌘Tab on the next launch even while AX is untrusted. The normal
    /// `syncNativeHotkeyOverride` later re-disables whatever the current trigger
    /// needs once the controller boots.
    static func healStaleSymbolicHotkeyDisable() {
        let defaults = UserDefaults.standard
        guard let raw = defaults.array(forKey: persistedDisabledKey) as? [Int], !raw.isEmpty else { return }
        let keys = raw.compactMap { PrivateAPI.SymbolicHotKey(rawValue: Int32($0)) }
        if !keys.isEmpty {
            PrivateAPI.setNativeCommandTabEnabled(true, keys)
        }
        defaults.removeObject(forKey: persistedDisabledKey)
        SymbolicHotkeyGuard.setDisabled([])
    }

    /// Decompose a recorded shortcut into a held modifier mask + tap keycode for
    /// the CGEvent tap. Returns `nil` when the user *cleared* the shortcut, so the
    /// trigger is disabled rather than re-armed on the default chord — `getShortcut`
    /// already resolves the declared default for a never-set shortcut, so a `nil`
    /// here means an explicit disable. Shift is dropped (reserved for reverse
    /// stepping); a hold modifier is guaranteed because the recorder rejects
    /// shortcuts without one.
    private static func hotkeyTrigger(
        for name: BetterShortcuts.Name
    ) -> (modifier: CGEventFlags, key: Int64)? {
        guard let shortcut = BetterShortcuts.getShortcut(for: name) else {
            return nil
        }
        var flags: CGEventFlags = []
        let modifiers = shortcut.modifiers
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        if flags.isEmpty { flags = .maskCommand }
        return (flags, Int64(shortcut.carbonKeyCode))
    }

    /// Carbon view of a configured trigger, for `RegisterEventHotKey` and native
    /// symbolic-hotkey matching. Mirrors `hotkeyTrigger(for:)` but in Carbon
    /// terms: a Carbon keycode + Carbon modifier mask, plus whether the hold
    /// modifier is exactly Command (used to decide symbolic-hotkey overlap).
    /// `nil` when the user cleared the shortcut (the trigger is disabled).
    private struct CarbonTrigger {
        let keyCode: UInt32
        let carbonModifiers: UInt32
        let isCommandOnly: Bool
    }

    private static func carbonTrigger(
        for name: BetterShortcuts.Name
    ) -> CarbonTrigger? {
        guard let shortcut = BetterShortcuts.getShortcut(for: name) else {
            return nil
        }
        let modifiers = shortcut.modifiers
        var carbon: UInt32 = 0
        if modifiers.contains(.command) { carbon |= UInt32(cmdKey) }
        if modifiers.contains(.option) { carbon |= UInt32(optionKey) }
        if modifiers.contains(.control) { carbon |= UInt32(controlKey) }
        if carbon == 0 { carbon = UInt32(cmdKey) }
        let isCommandOnly = modifiers.contains(.command)
            && !modifiers.contains(.option)
            && !modifiers.contains(.control)
            && !modifiers.contains(.shift)
        return CarbonTrigger(
            keyCode: UInt32(shortcut.carbonKeyCode),
            carbonModifiers: carbon,
            isCommandOnly: isCommandOnly
        )
    }

    private var phase: Phase {
        get { _phase }
        set {
            let wasIdle = _phase == .idle
            _phase = newValue
            if wasIdle != (newValue == .idle) {
                if newValue == .idle {
                    secureInputMonitor.stop()
                    heldPress = nil
                    RowLabels.setOffHandLetters([])
                    RowLabels.setHomeRowLetters([])
                } else {
                    dockPreviews?.dismiss()
                    RowLabels.setOffHandLetters(sessionOffHandLetters())
                    RowLabels.setHomeRowLetters(Preferences.shared.homeRowLetterHints ? KeyboardLayout.lettersByReach() : [])
                    if !handingOffWindowPick { Activator.beginActivation() }
                    secureInputMonitor.start()
                    cache.retryFailedAXObservers()
                }
            }
            hotkey.setSwitching(newValue.isSwitching)
            // Mirror the *visible* edge separately: the tap gates the in-panel
            // action keys + letter-jump on this so a panel-less `.primed` never
            // swallows ⌘W/⌘Q/etc. from the focused app (issue #16).
            hotkey.setPanelPresented(newValue.presentsPanel)
            // Liveness ceiling on `.primed` (see `primedWatchdog`). Arm on entry,
            // tear down on every other edge — `reveal()` → `.visible` and any
            // commit/cancel → `.idle` both pass through here, so the normal fast
            // path disarms it well before it could fire.
            if newValue.isPrimed {
                armPrimedWatchdog()
            } else {
                primedWatchdog?.invalidate()
                primedWatchdog = nil
            }
            // Liveness backstop for a stranded `.visible` release-to-commit panel
            // (issue #16). Synced on EVERY phase edge — deliberately NOT under the
            // `secureInputActive` gate below — so the common normal-input close
            // (commit/cancel → `.idle`) always tears it down, and a fresh `.visible`
            // arms it.
            syncVisibleReleaseBackstop()
            // Seed both open-edge stamps so the no-interaction force-close ceiling
            // and the late-capture adoption window are measured from when the
            // panel appeared. They diverge afterwards: steering bumps only the
            // former, and the latter must keep reporting the true age.
            if newValue == .visible {
                let now = Date()
                lastVisibleActivity = now
                visibleSince = now
            }
            // Returning to idle ends any scoped-shortcut open so the next plain
            // ⌘Tab is unfiltered. Single chokepoint — every exit path (commit,
            // cancel, dismiss) flows through here.
            if newValue == .idle {
                switchSessionKind = .none
                activeScope = nil
                scopeFrontPid = nil
                scopedHoldModifierMask = nil
                // Drop the per-shortcut override (#74) so the next plain ⌘Tab
                // resolves the global config/appearance, not the last shortcut's.
                activeFilterConfig = nil
                primedExcludedIndex = nil
                effective = .defaults
                syncTypeToSearchEnabled()
                // Restore the apps profile's in-panel action keys (#5) on close, so
                // an open path that bypasses `resolveActiveOptions` (the experimental
                // gesture trigger, which opens the apps switcher) uses the right
                // profile's keys instead of the last shortcut's. Change-guarded.
                activeTarget = .switchApps
                pushPanelKeyBindings()
                setActiveQuickJumpLetters([])
                // Bound the post-SEI force-close window to the panel that was open
                // across the flap, so a fresh panel opened later isn't force-closed
                // by a stale stamp (issue #16). A continuing flap re-stamps anyway.
                lastSecureInputClearedAt = nil
            }
            // Under Secure Event Input the in-panel nav chords are registered only
            // while the panel is open, so re-sync on the open⇄close edge. Gated on
            // `secureInputActive` so the common ⌘Tab path stays zero-cost.
            if secureInputActive && wasIdle != (newValue == .idle) {
                syncNativeHotkeyOverride()
            }
        }
    }

    private func sessionOffHandLetters() -> Set<Character> {
        guard Preferences.shared.oneHandLetterHints else { return [] }
        return Set(RowLabels.suffixAlphabet).subtracting(KeyboardLayout.letters(under: hotkey.triggerHand()))
    }

    /// Resolve the firing shortcut's per-shortcut override (#74) into the two
    /// per-reveal snapshots — `activeFilterConfig` (behavioral, threaded into the
    /// off-main catalog filter) and `effective` (appearance + reveal-time
    /// behavioral). Called once per trigger, before the reveal is scheduled. With
    /// no override, `activeFilterConfig` stays nil and `effective` resolves to the
    /// globals, so the common path is unchanged.
    private func resolveActiveOptions(for target: SwitchTarget) {
        let override = Preferences.shared.override(for: target)
        activeFilterConfig = override.isEmpty ? nil : CatalogFilter.overlay(CatalogFilter.config(), override)
        // ⌘` lists only the current app's windows, so excluding that app would empty it.
        if override.excludeCurrentApp == true, target != .switchWindows {
            let frontmost = NSWorkspace.shared.frontmostApplication
            activeFilterConfig?.excludedPid = frontmost?.pid
            activeFilterConfig?.excludedBundleID = frontmost?.bundleIdentifier
        }
        effective = Preferences.shared.effectiveSettings(for: override)
        syncTypeToSearchEnabled()
        activeTarget = target
        // Apply this profile's in-panel action keys (#5) for the reveal; the
        // change-guard skips the tap write when the map is unchanged.
        pushPanelKeyBindings()
    }

    /// Open the switcher already filtered to `scope` (#3). Driven by a user
    /// scoped shortcut via `ScopedSwitch.onTrigger` and committed when that
    /// shortcut's recorded hold modifier is released. A repeat press of the
    /// same chord while its panel is up steps the selection — the chord is a
    /// Carbon hotkey, so the panel never sees it as a keyDown and the tap's
    /// core-mask step path can't match it (#130).
    func openScoped(id: Int, scope: SwitchScope, shortcutName: String) {
        guard phase == .idle else {
            if case .scoped(let activeId) = activeTarget, activeId == id,
               phase == .visible, !tabDrillActive {
                // Through `handle`, not `advanceLinearVisible` directly (identical
                // step at `.visible`): the chokepoint stamps `lastVisibleActivity`,
                // so a user stepping *only* by repeat chord press isn't read as an
                // abandoned panel and force-closed after 4s under Secure Event
                // Input (issue #16's ceiling).
                handle(.nextApp)
            }
            return
        }
        guard let trigger = Self.hotkeyTrigger(for: BetterShortcuts.Name(shortcutName)) else {
            // Can only happen on a clear-shortcut race against the in-flight
            // Carbon event; log so a dead profile is diagnosable.
            Log.switcher.error("scoped shortcut \(id) fired without a recorded trigger")
            return
        }
        scopedHoldModifierMask = trigger.modifier
        resolveActiveOptions(for: .scoped(id))
        mru.syncFrontmost()
        let selfPid = getpid()
        // The frontmost app at trigger time (we're accessory, so it's the user's
        // real app) — needed for the current-app scope.
        if let front = NSWorkspace.shared.frontmostApplication, front.pid != selfPid {
            scopeFrontPid = front.pid
        } else {
            scopeFrontPid = nil
        }
        activeScope = scope
        // "Current app's windows" lists only the app the option would exclude (#190).
        if scope == .currentAppWindows {
            activeFilterConfig?.excludedPid = nil
            activeFilterConfig?.excludedBundleID = nil
        }
        primedApps = primedAppList()
        primedIndex = 0
        primedStepDelta = 0
        switchSessionKind = .none
        primedByHeldChord = true
        phase = .primed
        reveal()
    }

    /// Filter `rows` to the active scope. Operates on already content-filtered
    /// rows (the user's hide/minimized/Space-scope settings still apply); the
    /// scope narrows further. `.allAppsAllSpaces` only escapes the global
    /// Space scope when that scope is "all Spaces" (the cache already dropped
    /// out-of-scope windows otherwise — documented edge case).
    private func scopeFiltered(_ rows: [SwitcherRow], scope: SwitchScope) -> [SwitcherRow] {
        let windowed = rows.filter { $0.window != nil }
        let filtered: [SwitcherRow]
        switch scope {
        case .allAppsAllSpaces:
            filtered = windowed
        case .allAppsCurrentSpace:
            filtered = CatalogFilter.filterToCurrentSpace(windowed)
        case .currentAppWindows:
            if let pid = scopeFrontPid {
                filtered = windowed.filter { $0.pid == pid }
            } else {
                filtered = []
            }
        case .minimizedOnly:
            filtered = windowed.filter { $0.isMinimized }
        }
        // Never dead-end: if the scope matched nothing but there are windows to
        // show, fall back to all windows so the shortcut still opens a useful
        // panel instead of a silent no-op (e.g. "Minimized" bound while nothing
        // is minimized, or "Current app" when the front app has no AX windows).
        if filtered.isEmpty && !windowed.isEmpty {
            return windowed
        }
        return filtered
    }

    /// Collapse the rows to one per application when "Applications only" is on —
    /// classic ⌘Tab. Applied only on the app-switch reveal paths, never on the
    /// window-level ones: the ⌘` windows-only mode and the current-app /
    /// minimized scopes keep every window so they stay useful even while the
    /// global toggle is on (that's the whole point of ⌘` — see the user's per-app
    /// vs per-window split). All other scopes (and plain ⌘Tab) collapse.
    /// Apps whose rule groups their windows (#253) collapse on the same paths, alone.
    private func applyApplicationsOnly(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard appCollapseScope else { return rows }
        if effective.applicationsOnly {
            return CatalogFilter.collapseToApplications(rows, preferVisible: sinksMinimizedWindows)
        }
        guard !effective.groupedBundleIDs.isEmpty else { return rows }
        return CatalogFilter.collapseToApplications(rows, onlyBundleIDs: effective.groupedBundleIDs, preferVisible: sinksMinimizedWindows)
    }

    /// #159's sink switch. Governs whether a collapsed app row is upgraded past a
    /// minimized window: with sinking off the user asked for pure recency, so their
    /// most recent window represents the app even while it is minimized. Not
    /// per-shortcut overridable (`CatalogFilter.overlay` passes it through), so
    /// `activeFilterConfig` can never disagree with this read — as long as the
    /// key is only ever written through `Preferences` (an out-of-band `defaults
    /// write` is seen by `CatalogFilter.config()`'s raw read but not here until
    /// relaunch).
    private var sinksMinimizedWindows: Bool {
        Preferences.shared.sinkMinimizedWindows
    }

    /// True when the whole visible list is collapsed to one row per app. A grouped app
    /// alone (#253) is `collapsesApp(bundleID:)`, which gates the window drill.
    private var applicationsCollapseActive: Bool {
        effective.applicationsOnly && appCollapseScope
    }

    /// Whether this app's rows collapse to one: the whole list does, or its rule groups it (#253).
    private func collapsesApp(bundleID: String?) -> Bool {
        guard appCollapseScope else { return false }
        return effective.applicationsOnly || bundleID.map(effective.groupedBundleIDs.contains) == true
    }

    /// The reveal paths that may collapse at all: never ⌘`, the current-app or the minimized scope.
    private var appCollapseScope: Bool {
        guard !windowsOnlyMode else { return false }
        switch activeScope {
        case .currentAppWindows, .minimizedOnly: return false
        case .allAppsAllSpaces, .allAppsCurrentSpace, .none: return true
        }
    }

    private func prewarmPanel() {
        let placeholder = SwitcherRow(
            app: NSRunningApplication.current,
            window: nil,
            windowTitle: "",
            isMinimized: false,
            isPlaceholder: true
        )
        view.configure(rows: [placeholder], labels: [""], selectedIndex: 0, metrics: .baseline, effective: effective, highlightPrefix: "")
        panel.setFrame(NSRect(x: -20000, y: -20000, width: 200, height: 80), display: false)
        panel.orderFrontRegardless()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            // A chord fired during boot with a short reveal delay can present
            // the real panel inside this 50ms window — never hide a live one.
            guard let self, self.phase == .idle else { return }
            self.panel.orderOut(nil)
        }
    }

    func switcherViewDidSelectTab(_ index: Int) {
        guard tabDrillActive, tabTitles.indices.contains(index) else { return }
        tabIndex = index
        commitTab()
    }

    func switcherViewDidHoverTab(_ index: Int) {
        guard tabDrillActive, tabTitles.indices.contains(index), index != tabIndex else { return }
        tabIndex = index
        eachSwitcher { $0.setTabStripSelectedIndex(tabIndex) }
    }

    func switcherViewDidHover(index: Int) {
        guard phase == .visible else { return }
        lastVisibleActivity = Date() // #16: mouse steering keeps the panel alive
        // Screen coordinates: a re-listed shelf resizes the panel, which moves window coordinates.
        let point = NSEvent.mouseLocation
        let previous = lastHoverPoint
        lastHoverPoint = point
        guard rows.indices.contains(index), index != self.index else {
            cancelShelfHoverGrace()
            return
        }
        let graceOnThisRow = shelfHoverGrace.map { $0.timer.isValid && $0.index == index } ?? false
        if !shelf.isHidden, Self.pointerHeadsForShelf(from: previous, to: point, graceOnThisRow: graceOnThisRow) {
            armShelfHoverGrace(for: index)
            return
        }
        selectHoveredRow(index)
    }

    /// Down at least as steeply as sideways (screen y grows upward). A sideways
    /// scan of the apps selects at once; only a pointer that may be on its way
    /// to the shelf waits out the grace. A first sample has no direction, and a
    /// sideways jitter inside a row already in its grace does not end it (#308). Pure.
    nonisolated static func pointerHeadsForShelf(from previous: NSPoint?, to point: NSPoint, graceOnThisRow: Bool) -> Bool {
        guard let previous, !graceOnThisRow else { return true }
        let drop = previous.y - point.y
        return drop > 0 && drop >= abs(point.x - previous.x)
    }

    private static let shelfHoverGraceInterval: TimeInterval = 0.15

    /// #211: the pointer crosses other apps' rows on its way down to the shelf;
    /// selecting each would re-list the shelf from under it. The grace runs from
    /// the pointer's last move, not from entering the row: a tall List row or
    /// Previews tile takes longer than the grace to cross (#308).
    private func armShelfHoverGrace(for index: Int) {
        let pid = rows[index].pid
        if let pending = shelfHoverGrace, pending.timer.isValid, pending.index == index, pending.pid == pid {
            pending.timer.fireDate = Date(timeIntervalSinceNow: Self.shelfHoverGraceInterval)
            return
        }
        cancelShelfHoverGrace()
        let generation = revealGeneration
        let timer = Timer(timeInterval: Self.shelfHoverGraceInterval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.selectHoveredRowIfPointerStayed(index: index, pid: pid, generation: generation) }
        }
        RunLoop.main.add(timer, forMode: .common)
        shelfHoverGrace = (timer, index, pid)
    }

    private func cancelShelfHoverGrace() {
        shelfHoverGrace?.timer.invalidate()
        shelfHoverGrace = nil
    }

    /// A refresh during the grace can reorder `rows`: prefer the hovered index, else the same app.
    private func selectHoveredRowIfPointerStayed(index: Int, pid: pid_t?, generation: UInt64) {
        shelfHoverGrace = nil
        guard revealGeneration == generation, phase == .visible,
              view.bounds.contains(view.convert(panel.mouseLocationOutsideOfEventStream, from: nil))
                || mirrors.contains(where: { mirror in
                    let other = mirror.stack.switcher
                    return other.bounds.contains(other.convert(mirror.panel.mouseLocationOutsideOfEventStream, from: nil))
                }) else { return }
        if rows.indices.contains(index), rows[index].pid == pid {
            selectHoveredRow(index)
        } else if let pid, let moved = rows.firstIndex(where: { $0.pid == pid }) {
            selectHoveredRow(moved)
        }
    }

    private func selectHoveredRow(_ index: Int) {
        // Moving the selection off the drilled-in row drops drill mode — the
        // strip belongs to the previous row's tabs.
        if tabDrillActive { exitTabDrill() }
        self.index = index
        showSelection()
        schedulePrefetchForCurrentSelection()
    }

    func switcherViewDidClick(index: Int) {
        guard phase == .visible else { return }
        guard rows.indices.contains(index) else { return }
        if tabDrillActive { exitTabDrill() }
        self.index = index
        commit()
    }

    /// A hover action button on a specific row was clicked. Point the current
    /// index at that row, then run the same path as the keyboard W/M/H/Q actions
    /// (plus zoom, which has no keyboard binding).
    func switcherViewDidInvokeAction(_ action: RowAction, atIndex index: Int) {
        guard phase == .visible, rows.indices.contains(index) else { return }
        self.index = index
        showSelection()
        // The user is now interacting with the mouse: detach from the held
        // modifier so releasing ⌘ no longer commits (which would switch to the
        // app instead of running the clicked action). Commit stays available via
        // a tile click, Return, or Esc to dismiss.
        stickyOpen = true
        switch action {
        case .close:
            performCloseAction()
        case .minimize:
            performMinimizeAction()
        case .maximize:
            performOnVisibleTarget { Activator.zoomWindow($0) }
        case .hide:
            performOnVisibleTarget { Activator.hideApp($0) }
        case .quit:
            performQuitAction()
        case .forceQuit:
            performForceQuitAction()
        }
    }

    /// Refresh `lastVisibleActivity` on genuine user *steering* of the panel —
    /// navigation, search editing, drill nav. Deliberately NOT the in-panel action
    /// keys (close/quit/minimize/hide/fullscreen — those are the very symptom of a
    /// stranded swallow, and a user mashing ⌘W must not keep the panel alive), nor
    /// commit/escape/dismiss/releaseCmd (those already close it). Lets the
    /// no-interaction force-close distinguish "actively browsing" from "welded
    /// open and abandoned" (issue #16).
    private func noteSteeringActivity(for event: HotkeyTap.Event) {
        switch event {
        case .nextApp, .prevApp, .stepSelection, .nextWindow, .prevWindow, .nextRow, .prevRow,
             .spatialLeft, .spatialRight, .letterInput, .letterInputKey,
             .searchInput, .searchInputKey, .searchBackspace, .toggleSearch,
             .enterTabDrill, .exitTabDrill, .tabPrev, .tabNext:
            lastVisibleActivity = Date()
        default:
            break
        }
    }

    private func handle(_ event: HotkeyTap.Event) {
        noteSteeringActivity(for: event)
        switch event {
        case .nextApp:
            // Secure-input Carbon parity with the tap's drill branch: while
            // drilled, the trigger chord steps the tab strip — never the app
            // list underneath, which would desync the highlight from the strip.
            if tabDrillActive { advanceTab(by: 1) } else { appTriggerStep(by: 1) }
        case .prevApp:
            if tabDrillActive { advanceTab(by: -1) } else { appTriggerStep(by: -1) }
        case .stepSelection(let delta):
            if tabDrillActive { advanceTab(by: delta) } else { advance(by: delta, wrap: true) }
        case .nextWindow:
            handleWindowTrigger(delta: 1)
        case .prevWindow:
            handleWindowTrigger(delta: -1)
        case .nextRow:
            // Native ⌘Tab parity (#80): ↓ peeks the selected app's windows, but
            // only where it was a redundant linear wrap — list and multi-row
            // grids keep their vertical navigation.
            if Preferences.shared.windowDrillEnabled,
               DrillRouting.downArrowOpensWindowDrill(layoutMode: currentMetrics.layoutMode, rowsPerColumn: view.rowsPerColumn, searchActive: searchActive, tabDrillActive: tabDrillActive),
               enterWindowDrillIfEligible() {
                break
            }
            advanceVerticalOrLinear(by: 1)
        case .prevRow:
            advanceVerticalOrLinear(by: -1)
        case .spatialRight:
            advanceHorizontal(by: 1)
        case .spatialLeft:
            advanceHorizontal(by: -1)
        case .moveWindowLeft:
            performMove(.left)
        case .moveWindowRight:
            performMove(.right)
        case .moveWindowUp:
            performMove(.up)
        case .moveWindowDown:
            performMove(.down)
        case .tileLeft:
            arrangeFrontmost(.tileLeftHalf)
        case .tileRight:
            arrangeFrontmost(.tileRightHalf)
        case .tileTop:
            arrangeFrontmost(.tileTopHalf)
        case .tileBottom:
            arrangeFrontmost(.tileBottomHalf)
        case .tileTopLeft:
            arrangeFrontmost(.tileTopLeft)
        case .tileTopRight:
            arrangeFrontmost(.tileTopRight)
        case .tileBottomLeft:
            arrangeFrontmost(.tileBottomLeft)
        case .tileBottomRight:
            arrangeFrontmost(.tileBottomRight)
        case .maximizeWindow:
            arrangeFrontmost(.maximize)
        case .centerWindow:
            arrangeFrontmost(.center)
        case .restoreWindowFrame:
            performRestoreFrame()
        case .releaseCmd:
            handleModifierRelease()
        case .commit:
            commit()
        case .escape:
            if searchActive { exitSearch() } else { cancel() }
        case .dismiss:
            // Click outside the panel: always fully dismiss, even mid-search or
            // drilled into a tab strip, leaving the current window focused.
            cancel()
        case .panelClick(let point):
            // A tap-swallowed click inside the panel (#36): the CGEvent never
            // reaches AppKit, so run the same hit-test a native mouseDown
            // would. `.visible` gates out a click racing a commit's `vanish()`
            // across the tap-thread → main hop.
            guard phase == .visible else { return }
            heldPress = nil
            let clickedView = glassView(atWindowPoint: point)
            if Preferences.shared.clickOnMouseUp {
                let target = clickedView?.clickTarget(atWindowPoint: point)
                heldPress = HeldPress(target: target, startedOffGlass: clickedView == nil)
                // Detach from ⌘ already on the press, as `switcherViewDidInvokeAction` does on a click:
                // releasing ⌘ before the button would otherwise switch apps instead of running the action.
                if case .action = target { stickyOpen = true }
                return
            }
            guard let clickedView else {
                // The gap and the clear sides around the narrower block (#211) are
                // inside the panel frame the tap hit-tests, but outside the glass.
                if Preferences.shared.clickOutsideToDismiss { cancel() }
                return
            }
            clickedView.handleClick(atWindowPoint: point)
        case .panelMouseDragged(let point):
            guard phase == .visible, heldPress != nil else { return }
            // Both views, so the one the drag left drops its hover: AppKit sends no
            // `mouseExited` for drags the tap swallowed.
            view.pointerMoved(toWindowPoint: point)
            if !shelf.isHidden { shelf.pointerMoved(toWindowPoint: point) }
        case .panelMouseUp(let point):
            guard phase == .visible, let press = heldPress else { return }
            heldPress = nil
            guard let releasedView = glassView(atWindowPoint: point) else {
                // Pressed and released off the glass: the deferred click-outside-to-dismiss.
                if press.startedOffGlass, Preferences.shared.clickOutsideToDismiss { cancel() }
                return
            }
            guard let target = Self.releaseTarget(
                pressed: press.target,
                released: releasedView.clickTarget(atWindowPoint: point)) else { return }
            releasedView.perform(target)
        case .toggleSearch:
            toggleSearch()
        case .searchInput(let ch):
            handleSearchInput(ch)
        case .searchBackspace:
            handleSearchBackspace()
        case .closeWindow:
            performCloseAction()
        case .minimizeWindow:
            performMinimizeAction()
        case .fullscreen:
            performOnVisibleTarget { Activator.toggleFullscreen($0) }
        case .hideApp:
            performOnVisibleTarget { Activator.hideApp($0) }
        case .quitApp:
            performQuitAction()
        case .forceQuitApp:
            performForceQuitAction()
        case .enterTabDrill:
            // On a collapsed multi-window row the window strip wins `\` (#80):
            // each window may itself own a tab set, so windows are the outer
            // level. Single-window rows keep the existing tab drill.
            if !enterWindowDrillIfEligible() { enterTabDrill() }
        case .exitTabDrill:
            exitTabDrill()
        case .tabPrev:
            advanceTab(by: -1)
        case .tabNext:
            advanceTab(by: 1)
        case .commitTab:
            commitTab()
        case .letterInput(let ch):
            handleLetter(ch)
        case .letterInputKey(let keyCode):
            // Secure-input Carbon path, read as the tap reads it: with hints off the key types the
            // active layout's letter or digit into a query (#242), else it jumps by its Latin letter (#184).
            let ch = effective.letterHintsEnabled
                ? KeyboardLayout.jumpCharacter(for: keyCode)
                : KeyboardLayout.character(for: keyCode).flatMap(HotkeyTap.typeToSearchLetter)
            if let ch {
                handleLetter(Character(ch.lowercased()))
            }
        case .searchInputKey(let keyCode):
            if let ch = KeyboardLayout.character(for: keyCode) {
                handleSearchInput(ch)
            }
        }
    }

    /// The window shelf or the switcher, whichever glass contains a window-local point.
    private func glassView(atWindowPoint point: NSPoint) -> SwitcherView? {
        if !shelf.isHidden, shelf.bounds.contains(shelf.convert(point, from: nil)) { return shelf }
        if view.bounds.contains(view.convert(point, from: nil)) { return view }
        return nil
    }

    /// Like a menu (#247): a release on a row or tab acts on it, anywhere else cancels.
    /// A hover action (close, quit) needs press and release on the same button of the same window.
    nonisolated static func releaseTarget(
        pressed: SwitcherView.ClickTarget?,
        released: SwitcherView.ClickTarget?
    ) -> SwitcherView.ClickTarget? {
        guard let released else { return nil }
        if case .action = released, released != pressed { return nil }
        return released
    }

    nonisolated static func windowTriggerStepsAppsBackward(
        session: SwitchSessionKind,
        backtickReversesAppSwitching: Bool
    ) -> Bool {
        backtickReversesAppSwitching && session == .appSwitching
    }

    /// Native ⌘Tab parity: an app-trigger press during a window-switch session
    /// (⌘` then Tab with ⌘ still held) hands off to the app switcher instead of
    /// stepping the frontmost app's window list. The window pick (the primed step
    /// or the highlighted row) is committed first, as native ⌘` has already switched.
    private func appTriggerStep(by delta: Int) {
        if switchSessionKind == .windowSwitching {
            // commit() lands the window pick and returns to `.idle`
            // synchronously, so advance() opens a fresh app-switch session.
            commit()
            handingOffWindowPick = true
        }
        advance(by: delta, wrap: true)
        handingOffWindowPick = false
    }

    private func handleWindowTrigger(delta: Int) {
        if tabDrillActive {
            advanceTab(by: delta)
        } else if Self.windowTriggerStepsAppsBackward(
            session: switchSessionKind,
            backtickReversesAppSwitching: Preferences.shared.backtickReversesAppSwitching
        ) {
            advance(by: -delta, wrap: true)
        } else {
            advanceWindowsOnly(by: delta)
        }
    }

    private func handleLetter(_ ch: Character) {
        guard phase == .visible, !rows.isEmpty else { return }
        // Letter hints off (for this reveal — a per-shortcut override wins over
        // the global): typing filters via fuzzy search instead of jumping to a
        // hint. The first keystroke opens search; once the tap is in search
        // mode the rest arrive as `.searchInput`, so handling the opener (and any
        // stragglers, since searchActive is already true then) here is enough.
        if !effective.letterHintsEnabled {
            guard Preferences.shared.fuzzySearchEnabled else { return }
            if !searchActive { enterSearch() }
            handleSearchInput(ch)
            return
        }
        guard !labels.isEmpty else { return }

        let attempt = letterBuffer + String(ch)

        if let idx = labels.firstIndex(of: attempt) {
            let isPrefixOfLonger = labels.contains { $0 != attempt && $0.hasPrefix(attempt) }
            if isPrefixOfLonger {
                letterBuffer = attempt
                refreshDisplay(resetSelectionToTop: true)
                scheduleLetterBufferReset()
                return
            }
            index = idx
            eachSwitcher { $0.setSelectedIndex(idx) }
            // No resetLetterBuffer() before commit: its refreshDisplay()
            // restores selection by (pid, title) key, which collides for
            // same-titled windows and would snap `index` back onto the first
            // duplicate before commit() reads rows[index]. commit() clears the
            // buffer (and its timer) on teardown, with the refresh skipped.
            commit()
            return
        }

        if labels.contains(where: { $0.hasPrefix(attempt) }) {
            letterBuffer = attempt
            refreshDisplay(resetSelectionToTop: true)
            scheduleLetterBufferReset()
            return
        }

        let single = String(ch)
        if let idx = labels.firstIndex(of: single) {
            let isPrefixOfLonger = labels.contains { $0 != single && $0.hasPrefix(single) }
            if isPrefixOfLonger {
                letterBuffer = single
                refreshDisplay(resetSelectionToTop: true)
                scheduleLetterBufferReset()
                return
            }
            index = idx
            eachSwitcher { $0.setSelectedIndex(idx) }
            // No resetLetterBuffer() before commit: its refreshDisplay()
            // restores selection by (pid, title) key, which collides for
            // same-titled windows and would snap `index` back onto the first
            // duplicate before commit() reads rows[index]. commit() clears the
            // buffer (and its timer) on teardown, with the refresh skipped.
            commit()
            return
        }
        if labels.contains(where: { $0.hasPrefix(single) }) {
            letterBuffer = single
            refreshDisplay(resetSelectionToTop: true)
            scheduleLetterBufferReset()
            return
        }
        letterBuffer = ""
        refreshDisplay()
    }

    private func scheduleLetterBufferReset() {
        letterBufferTimer?.invalidate()
        let timer = Timer(timeInterval: letterChainTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                // Timeout elapsed: drop the prefix AND restore the pre-typing
                // display — `resetLetterBuffer` clears the buffer and refreshes,
                // so the highlight disappears and the rows return to the order
                // they had before the letters were typed.
                self?.resetLetterBuffer()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        letterBufferTimer = timer
    }

    private func resetLetterBuffer() {
        let hadPrefix = !letterBuffer.isEmpty
        letterBuffer = ""
        letterBufferTimer?.invalidate()
        letterBufferTimer = nil
        if hadPrefix, phase == .visible {
            refreshDisplay()
        }
    }

    private func advanceWindowsOnly(by delta: Int) {
        switch phase {
        case .idle:
            mru.syncFrontmost()
            let selfPid = getpid()
            guard let front = NSWorkspace.shared.frontmostApplication,
                  front.pid != selfPid else { return }
            // Promote the truly-current window of the front app to MRU[0]
            // before reveal() freezes the snapshot. Catches manual clicks the
            // user made between Cmd+` chords that our own activations did not
            // see. Resolved off-main (the AX query can stall on an unresponsive
            // app — never block the main run loop here): the bump is not consumed
            // synchronously below (the snapshot is sorted later, on the reveal
            // timer), so it can land asynchronously and still order this chord.
            handleFocusChange(pid: front.pid)
            resolveActiveOptions(for: .switchWindows)
            switchSessionKind = .windowSwitching
            windowsOnlyMode = true
            windowsOnlyPid = front.pid
            windowsOnlyPrimedDelta = delta
            primedApps = [front]
            primedIndex = 0
            primedStepDelta = 0
            schedulePrimedReveal()
        case .primed:
            windowsOnlyPrimedDelta += delta
        case .visible:
            advanceLinearVisible(by: delta, wrap: true)
        }
    }

    private func startPrimed(delta: Int, sort: SwitcherSortOrder) {
        let frontPid = mru.order.first
        let frontApp = primedApps.first { $0.pid == frontPid }
            ?? NSWorkspace.shared.frontmostApplication.flatMap { $0.pid == frontPid ? $0 : nil }
        let front = PrimedSelection.frontSlot(of: frontApp, in: primedApps, sort: sort, pinned: Preferences.shared.pinnedBundleIDs)
        primedExcludedIndex = front.missingAt
        let start = PrimedSelection.start(
            count: primedApps.count, delta: delta, anchor: front.anchor,
            startsInMiddle: PrimedSelection.startsInMiddle(sort: sort, selection: Preferences.shared.initialSelection),
            excludedAt: front.missingAt)
        primedIndex = start.index
        primedStepDelta = start.step
        primedFirstDirection = delta > 0 ? 1 : -1
    }

    /// Pure: initial selection for a scoped open. Row 0 unless the frontmost
    /// app's window leads the scoped rows — then row 1, so releasing the
    /// modifier lands on the previous in-scope window instead of re-activating
    /// the current one (#130).
    nonisolated static func scopedInitialIndex(
        firstRowPid: pid_t?, frontPid: pid_t?, count: Int
    ) -> Int {
        (count > 1 && firstRowPid != nil && firstRowPid == frontPid) ? 1 : 0
    }

    /// The quick-tap list: the filtered fast app list without the excluded current app (#190).
    private func primedAppList() -> [NSRunningApplication] {
        var apps = AppCatalog.fastAppList(orderedBy: mru.order, regularApps: cache.regularApps(),
                                          filter: activeFilterConfig, windowedPids: cache.windowedPids())
        if let pid = activeFilterConfig?.excludedPid { apps.removeAll { $0.pid == pid } }
        return apps
    }
    private func advance(by delta: Int, wrap: Bool) {
        switch phase {
        case .idle:
            mru.syncFrontmost()
            resolveActiveOptions(for: .switchApps)
            primedApps = primedAppList()
            // No empty-list bail: with every app filtered out (e.g. a lone
            // windowless Finder under its when-no-windows exception, #112) a
            // quick tap must no-op — commit() has nothing to activate — and a
            // held ⌘ still reveals the #31 empty state.
            switchSessionKind = .appSwitching
            startPrimed(delta: delta, sort: effective.sortOrder)
            schedulePrimedReveal()
        case .primed:
            guard !primedApps.isEmpty else { return }
            if wrap {
                primedIndex = ((primedIndex + delta) % primedApps.count + primedApps.count) % primedApps.count
            } else {
                primedIndex = max(0, min(primedApps.count - 1, primedIndex + delta))
            }
            primedStepDelta += delta
        case .visible:
            advanceLinearVisible(by: delta, wrap: wrap)
        }
    }

    private func advanceLinearVisible(by delta: Int, wrap: Bool) {
        guard !rows.isEmpty else { return }
        if wrap {
            index = ((index + delta) % rows.count + rows.count) % rows.count
        } else {
            index = max(0, min(rows.count - 1, index + delta))
        }
        showSelection()
        schedulePrefetchForCurrentSelection()
    }

    private func advanceColumn(by delta: Int) {
        guard !rows.isEmpty else { return }
        let rpc = max(1, view.rowsPerColumn)
        let candidate = index + delta * rpc
        index = max(0, min(rows.count - 1, candidate))
        showSelection()
    }

    /// In icon-dock mode with 2+ rows, Up/Down picks the tile in the
    /// neighboring row whose horizontal midpoint is closest to the current
    /// tile's, wrapping to the opposite-end row at the edges. In list mode it
    /// wraps within the current column (stays in same column). In single-row
    /// icon-dock it falls back to linear wrap.
    private func advanceVerticalOrLinear(by delta: Int) {
        if phase == .visible,
           currentMetrics.layoutMode.isGridLike,
           view.rowsPerColumn > 1 {
            if let newIndex = view.neighboringRowIndex(from: index, direction: delta, wrap: true) {
                index = newIndex
                showSelection()
            }
            return
        }
        if phase == .visible, currentMetrics.layoutMode == .list {
            wrapWithinColumn(by: delta)
            return
        }
        advance(by: delta, wrap: true)
    }

    /// In multi-column list mode, Left/Right jumps a full column over and
    /// wraps between the first and last columns. In single-column list or
    /// icon-dock, it falls back to linear wrap.
    private func advanceHorizontal(by delta: Int) {
        if phase == .visible, currentMetrics.layoutMode == .list {
            if view.columnCount > 1 {
                wrapBetweenColumns(by: delta)
            } else {
                advanceLinearVisible(by: delta, wrap: true)
            }
            return
        }
        advance(by: delta, wrap: true)
    }

    /// Within the current list-mode column, advance by `delta` and wrap at the
    /// top/bottom of that column (respecting that the last column may have
    /// fewer items than rowsPerColumn).
    private func wrapWithinColumn(by delta: Int) {
        guard !rows.isEmpty else { return }
        let rpc = max(1, view.rowsPerColumn)
        let currentCol = index / rpc
        let currentRow = index % rpc
        let firstInCol = currentCol * rpc
        let lastInColExclusive = min(firstInCol + rpc, rows.count)
        let itemsInCol = max(1, lastInColExclusive - firstInCol)
        let newRow = ((currentRow + delta) % itemsInCol + itemsInCol) % itemsInCol
        index = firstInCol + newRow
        showSelection()
    }

    /// Move horizontally between list-mode columns with wrap. The row offset
    /// within the column is preserved (clamped if the target column is short).
    private func wrapBetweenColumns(by delta: Int) {
        guard !rows.isEmpty else { return }
        let rpc = max(1, view.rowsPerColumn)
        let cols = max(1, view.columnCount)
        let currentCol = index / rpc
        let currentRow = index % rpc
        let newCol = ((currentCol + delta) % cols + cols) % cols
        let firstInNewCol = newCol * rpc
        let lastInNewColExclusive = min(firstInNewCol + rpc, rows.count)
        let itemsInNewCol = max(1, lastInNewColExclusive - firstInNewCol)
        let newRow = min(currentRow, itemsInNewCol - 1)
        index = firstInNewCol + newRow
        showSelection()
    }

    /// Arm the `.primed` liveness watchdog (see `primedWatchdog`). A classic
    /// run-loop timer in `.common` modes, mirroring `revealTimer`'s scheduling.
    /// It already fires on main, so handle it inline; deferring through a Task
    /// could let an old watchdog cancel a newly primed session. Re-checks
    /// `phase` on fire, so a normal primed→visible/idle transition that already
    /// disarmed it — or a later re-armed `.primed` — makes the stale fire a no-op.
    private func armPrimedWatchdog() {
        primedWatchdog?.invalidate()
        let timer = Timer(timeInterval: Self.primedWatchdogTimeout, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.phase.isPrimed else { return }
                Log.switcher.warning("primed phase exceeded watchdog ceiling — forcing idle")
                self.cancel()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        primedWatchdog = timer
    }

    /// Arm or tear down `visibleReleaseBackstop` to match the current state.
    /// Idempotent — a no-op when the desired and actual states already agree — so
    /// it is safe to call from every edge that can change the decision: the single
    /// `phase` chokepoint, the `stickyOpen` / `tabDrillActive` `didSet`s, and a
    /// secure-input transition. Costs nothing while the switcher is closed (the
    /// decision is false at `.idle`, so no timer is ever scheduled).
    private func syncVisibleReleaseBackstop() {
        let want = Self.shouldArmVisibleReleaseBackstop(
            phase: phase,
            primedByHeldChord: primedByHeldChord,
            stickyOpen: stickyOpen,
            tabDrillActive: tabDrillActive,
            secureInputActive: secureInputActive
        )
        // Single source of truth for the tap's weld self-heal gate (issue #16):
        // this predicate already marks a held-chord release-to-commit panel, and
        // this method is invoked from every edge that can change it (the `phase`
        // chokepoint, the `stickyOpen` / `tabDrillActive` didSets, secure-input
        // transitions), so the tap flag can never miss a mutation site. The only
        // divergence from the heal predicate (`|| tabDrillActive`) is unobservable
        // at the gate — drill keyDowns are fully handled and return earlier in the
        // tap, before the swallow gate is reached.
        // HotkeyTap only knows the two core trigger masks. Scoped sessions use
        // the timer below, so they must not enter its core-only weld detector.
        hotkey.setModifierHeldPanel(want && scopedHoldModifierMask == nil)
        if want {
            guard visibleReleaseBackstop == nil else { return }
            let timer = Timer(timeInterval: Self.visibleReleaseBackstopInterval, repeats: true) { [weak self] _ in
                // The timer fires on the main run loop (added below), so stay on it
                // inline rather than hopping through `Task { @MainActor }` (mirrors
                // the reveal timer in `schedulePrimedReveal`).
                MainActor.assumeIsolated { self?.visibleReleaseBackstopFired() }
            }
            RunLoop.main.add(timer, forMode: .common)
            visibleReleaseBackstop = timer
        } else {
            visibleReleaseBackstop?.invalidate()
            visibleReleaseBackstop = nil
        }
    }

    /// One `visibleReleaseBackstop` tick. Stand down if the panel is no longer in a
    /// backstopped state; otherwise re-read the live physical modifier and, only if
    /// the hold modifier is genuinely up, route through the same chokepoint the
    /// tap's `.releaseCmd` uses — recovering a panel whose ⌘-release `flagsChanged`
    /// was dropped. A still-held ⌘ (`holdReleaseAlreadyMissed() == false`) is a
    /// no-op, so a user mid-decision is never committed out from under (issue #16).
    private func visibleReleaseBackstopFired() {
        guard Self.shouldArmVisibleReleaseBackstop(
            phase: phase,
            primedByHeldChord: primedByHeldChord,
            stickyOpen: stickyOpen,
            tabDrillActive: tabDrillActive,
            secureInputActive: secureInputActive
        ) else {
            syncVisibleReleaseBackstop()
            return
        }
        // Fast path: the live modifier state confirms ⌘ is up — honour the missed
        // release immediately (commit), exactly as the tap's `.releaseCmd` would.
        if holdReleaseAlreadyMissed() {
            Log.switcher.warning("visible panel outlived its ⌘-release — recovering (issue #16)")
            handleModifierRelease()
            return
        }
        // Robust path — Secure Event Input ONLY: there the tap is deaf and
        // HoldModifierMonitor's release poll reads the same `CGEventSource.flagsState`
        // that can stick reporting ⌘-held, so the ⌘-up is lost AND the fast path
        // above can't see it — the panel welds open with the tap swallowing ⌘W/⌘Q.
        // The no-interaction ceiling is the only flagsState-independent way out
        // (issue #16). Under NORMAL input the session ∪ HID state (`holdFlags`) is
        // authoritative: any dropped release is recovered by the fast path within a
        // tick, so a still-visible
        // panel means ⌘ is GENUINELY held — keep it up. Force-closing there yanked
        // the panel out from under a user holding ⌘ and reading it without steering.
        guard let last = lastVisibleActivity else { return }
        let idle = Date().timeIntervalSince(last)
        // A ⌘-held latch can outlive the SEI→OFF edge, so the force-close also
        // covers a bounded window after the last flap cleared (issue #16).
        let withinPostSecure = lastSecureInputClearedAt.map {
            Date().timeIntervalSince($0) < Self.postSecureLatchWindow
        } ?? false
        if Self.shouldForceCloseStrandedVisible(
            secureInputActive: secureInputActive,
            withinPostSecureWindow: withinPostSecure,
            idle: idle
        ) {
            let reason = secureInputActive ? "under secure input" : "after a secure-input flap"
            Log.switcher.error("visible panel stranded \(Int(idle))s with no interaction \(reason) — force-closing (issue #16)")
            // The user has moved on by now; don't yank focus back to the app that
            // was frontmost at open — just dismiss so the tap stops swallowing ⌘W.
            previousFrontmostApp = nil
            cancel()
        }
    }

    private func schedulePrimedReveal() {
        primedByHeldChord = true
        phase = .primed
        // Fast-tap rescue: a very fast ⌘⇥ can land the ⌘-up `flagsChanged` on the
        // tap thread before this `.primed` transition set `switchingFlag`, so the
        // tap dropped `.releaseCmd` (it gates on `isSwitchingNow()`) and the panel
        // would open with nothing left to dismiss it. We just set `.primed`, so the
        // tap now catches any *later* release — but a release that already happened
        // is only recoverable here: re-read the live modifier state and, if neither
        // hold modifier is still down, commit the primed pick now instead of
        // revealing a stranded panel. Route through handleModifierRelease so the
        // quick-tap stay-open opt-in (#91) can park instead — with the option
        // off it reaches commit() through identical inert branches.
        if holdReleaseAlreadyMissed() {
            handleModifierRelease()
            return
        }
        // Resolve the user's current window off-main now, while we wait out the
        // tap-vs-hold delay, so reveal() doesn't stall its critical path on a
        // synchronous AX read (up to 0.25s when the frontmost app is busy).
        prefetchOpenFocusedWindow()
        // Titles that changed while the panel was hidden were only noted; re-scan
        // those apps in the same delay so the rows and the window shelf open current.
        cache.rescanAppsWithChangedTitles()
        // Inline browser-tab mode: warm the per-window tab cache during the same
        // hold delay so the first reveal expands straight to tabs instead of
        // showing windows that flicker into tabs after the Apple Events round-trip.
        prewarmBrowserTabs()
        revealTimer?.invalidate()
        let timer = Timer(timeInterval: revealDelay, repeats: false) { [weak self] _ in
            // The timer already fires on the main run loop (added below), so run
            // reveal() inline instead of bouncing through `Task { @MainActor }`:
            // that hop cost an extra executor turn and, under a main-thread
            // notification storm, queued reveal() behind every other pending
            // MainActor task at the exact moment the panel should appear.
            MainActor.assumeIsolated { self?.reveal() }
        }
        RunLoop.main.add(timer, forMode: .common)
        revealTimer = timer
    }

    /// The one screen this open session uses for positioning AND metrics, so the
    /// two never disagree. Mouse/main resolve live; `.activeWindow` uses the
    /// off-main capture (`openTargetScreen`) with the panel's fallback chain.
    private func resolveSessionScreen() -> NSScreen {
        // Map the captured screen to a still-connected one by frame (NSScreen
        // instances are recreated on reconfig; a disconnected display has no
        // frame match → nil → graceful cursor/main fallback).
        let captured = openTargetScreen.flatMap { captured in
            NSScreen.screens.first { $0.frame == captured.frame }
        }
        return SwitcherPanel.preferredScreen(
            mode: Preferences.shared.switcherDisplayMode,
            capturedScreen: captured
        )
    }

    /// Re-position/re-size the visible panel for `screen`. Mirrors the recompute
    /// in `handleScreenParametersChange()`; `refreshDisplay()` re-presents.
    private func applySessionScreen(_ screen: NSScreen) {
        preparePanels(on: screen)
        currentMetrics = makeMetrics()
        refreshDisplay()
    }

    /// After a late screen capture lands, move the already-shown panel to it,
    /// but only if the screen actually changed, to avoid needless relayout/
    /// flicker when the fallback already matched the captured display.
    private func reapplySessionScreenIfChanged() {
        guard phase == .visible else { return }
        let resolved = resolveSessionScreen()
        guard resolved.frame != panel.targetScreen?.frame else { return }
        applySessionScreen(resolved)
    }

    /// How long after the panel appears a late screen capture may still move it.
    /// Past this the correction is worse than the miss: the user is already
    /// reading rows on the fallback display, and yanking the panel to another
    /// monitor mid-cycle loses their place.
    ///
    /// A healthy app answers in single-digit milliseconds, and a wedged one still
    /// lands: the whole capture is bounded to ~0.3s (see `Activator.axScanTimeout`,
    /// which documents the sum), comfortably inside this window. What can still
    /// miss is a capture that *started* late — a gesture open racing a slow app
    /// switch — so the drop stays rather than being tuned away, and is logged so
    /// "the mode didn't apply" is diagnosable instead of silent.
    private static let lateScreenAdoptionWindow: TimeInterval = 0.6

    /// Adopt a capture that landed after the panel was already presented. No-op
    /// when it resolves to no live screen (leaving the fallback in place) or when
    /// the panel has been up too long to move without disorienting the user.
    private func adoptLateTargetScreen(_ target: ScreenSelection.CaptureTarget?) {
        guard let shown = visibleSince else { return }
        let age = Date().timeIntervalSince(shown)
        guard age < Self.lateScreenAdoptionWindow else {
            if target != nil {
                // .info, not .debug: os_log discards debug by default, so a drop
                // logged at that level is exactly as silent as no log at all — and
                // this fires at most once per open, only on the failure path.
                Log.switcher.info("display placement: capture landed \(age, format: .fixed(precision: 3))s after present, past the \(Self.lateScreenAdoptionWindow, format: .fixed(precision: 2))s window — leaving the panel put")
            }
            return
        }
        guard let target, let resolved = screen(for: target) else { return }
        openTargetScreen = resolved
        reapplySessionScreenIfChanged()
    }

    /// Convert AX (top-left) window bounds to Cocoa and pick the max-overlap
    /// screen. Main-actor only (`NSScreen.screens`). nil if no screen overlaps.
    private func screen(forAXBounds ax: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        // The AX↔Cocoa flip is anchored to the "Main display". `NSScreen.screens`
        // order is not guaranteed primary-first, so resolve it by origin (mirrors
        // `mainDisplayScreen()` / `cgGlobalFrame`) — using `screens.first` here
        // would flip against the wrong height when displays are reordered. The
        // `?? screens.first` is an unreachable default (a live system always has
        // an origin-zero display); an empty `screens` yields nil and bails.
        guard let primaryMaxY = (screens.first(where: { $0.frame.origin == .zero })
            ?? screens.first)?.frame.maxY else { return nil }
        let cocoa = ScreenSelection.cocoaRect(forAXBounds: ax, primaryMaxY: primaryMaxY)
        guard let i = ScreenSelection.indexOfMaxOverlap(rect: cocoa, screenFrames: screens.map(\.frame)) else { return nil }
        return screens[i]
    }

    /// Which signal the live display mode wants captured. Both inputs are
    /// main-actor-only reads, so this is resolved here and handed to the off-main
    /// `captureTarget`; `screensHaveSeparateSpaces` is a cached system flag, not a
    /// WindowServer round-trip.
    private var captureNeed: ScreenSelection.CaptureNeed {
        ScreenSelection.CaptureNeed(Preferences.shared.switcherDisplayMode,
                                    separateSpaces: NSScreen.screensHaveSeparateSpaces)
    }

    /// Off-main half of display placement: one CGS/CGWindowList pass yielding the
    /// target the main actor turns into a screen. `bounds` is the frontmost app's
    /// focused-window geometry when the caller already has it — the reveal worker
    /// reads it in the same round-trip as the window title (`scanPlacement`), so
    /// it costs nothing extra — and `pid` its owner, which lets `.activeApp` fall
    /// back to another window of the same app; nil when the frontmost app was us.
    /// Returns nil when nothing resolves, leaving the panel's cursor → main-display
    /// chain to place the switcher.
    ///
    /// Every signal `.activeWindow` can use lives here, so `preferredScreen` never
    /// has to reach for one: `nonisolated` and meant to be called off the main
    /// thread, because both remaining branches block on cross-process IPC.
    nonisolated private static func captureTarget(_ need: ScreenSelection.CaptureNeed,
                                                  bounds: CGRect?,
                                                  pid: pid_t?) -> ScreenSelection.CaptureTarget? {
        switch need {
        case .live:
            return nil
        case .activeMonitor:
            // Displays have separate Spaces, so the bright-menu-bar display is
            // authoritative: it does NOT follow the mouse and is right even with no
            // focused window (a bare desktop). The window the caller measured is
            // the fallback for the rare case that lookup fails.
            if let id = PrivateAPI.activeMenuBarDisplayID() { return .displayID(id) }
            return bounds.map(ScreenSelection.CaptureTarget.axBounds)
        case .activeApp:
            // Displays share one Space, so the app's own window geometry is asked
            // FIRST and the menu bar only as a last resort. Order is the whole
            // fix: there is a single menu bar here, on the main display, so asking
            // it first would succeed with the same answer every time and pin every
            // open to the main display — a wrong answer that never falls through.
            if let bounds { return .axBounds(bounds) }
            if let bounds = pid.flatMap(Activator.frontWindowBounds(pid:)) { return .axBounds(bounds) }
            // No window anywhere to measure: the desktop is frontmost (Finder with
            // no windows) or a menu-bar-only app is. Nothing can lose to the menu
            // bar here, so it gets the last word rather than dropping to the cursor
            // — still off-main, unlike asking for it during placement.
            return PrivateAPI.activeMenuBarDisplayID().map(ScreenSelection.CaptureTarget.displayID)
        }
    }

    /// Main-actor half: place a capture on a live screen. Nil when the display
    /// went away or no screen overlaps the bounds.
    private func screen(for target: ScreenSelection.CaptureTarget) -> NSScreen? {
        switch target {
        case .displayID(let id): return SwitcherPanel.screen(forDisplayID: id)
        case .axBounds(let bounds): return screen(forAXBounds: bounds)
        }
    }

    /// A stale capture would bump the previous session's browser tab on the next quick tap.
    private func clearFocusedWindowCapture() {
        openFocusedWindow = nil
        openFocusedWindowTitle = ""
        prefetchedFocusedWindow = nil
        prefetchedFocusedWindowTitle = ""
    }

    /// Resolve the frontmost app's focused window off the main thread during the
    /// primed phase so the work overlaps the reveal delay instead of stalling
    /// `reveal()`. `openFocusedWindow` is what window-management chords act on
    /// for the whole open session; the frontmost pid is captured now (cheap, on
    /// main, while the user's app is still frontmost) and the blocking AX read
    /// runs off-main. `reveal()` consumes the result, or falls back to a
    /// synchronous read if this hasn't landed yet (e.g. an immediate reveal that
    /// skips the primed timer).
    private func prefetchOpenFocusedWindow() {
        prefetchedFocusedWindow = nil
        prefetchedFocusedWindowTitle = ""
        prefetchedTarget = nil
        let selfPid = getpid()
        guard let front = NSWorkspace.shared.frontmostApplication,
              front.pid != selfPid else { return }
        let pid = front.pid
        let need = captureNeed
        focusedWindowCaptureGen &+= 1
        let gen = focusedWindowCaptureGen
        DispatchQueue.global(qos: .userInteractive).async {
            let window = Activator.focusedWindow(pid: pid)
            // One round-trip for both: the title is needed either way, and the
            // bounds ride along for free (see `Activator.scanPlacement`).
            let placement = window.map(Activator.scanPlacement(of:))
            let title = placement?.title ?? ""
            let target = Self.captureTarget(need, bounds: placement?.bounds, pid: pid)
            let wid = window.map { PrivateAPI.cgWindowId(of: $0) } ?? 0
            let isStandard = placement?.isStandard ?? false
            DispatchQueue.main.async { [weak self] in
                guard let self, gen == self.focusedWindowCaptureGen else { return }
                // Self-heal the window MRU with the chord anchor (#85): whatever
                // window was focused when the chord started belongs at MRU front,
                // even if the AX focus notification that should have put it there
                // never arrived (new window, Dock click, link-driven app switch).
                // The wid and the subrole were resolved on the same off-main pass,
                // so this costs the reveal path nothing. Skipped once the session
                // is over (`.idle`): the commit already bumped its target, and a
                // late stale anchor must not outrank it.
                if wid != 0, self.phase != .idle {
                    self.windowMRU.noteChordAnchor(pid: pid, wid: wid, isStandard: isStandard)
                    self.recaptureLeavingWindow(wid)
                }
                // `.primed` only: reveal() consumes + nils this and flips to
                // `.visible`, so a landing after reveal (or after a cancel to
                // `.idle`) is unwanted and must be dropped — otherwise it would
                // re-arm a stale capture that a later gesture/scoped open (which
                // skip the primed prefetch) would adopt.
                guard self.phase == .primed else { return }
                self.prefetchedFocusedWindow = window
                self.prefetchedFocusedWindowTitle = title
                self.prefetchedTarget = target.flatMap { self.screen(for: $0) }.map { (need, $0) }
            }
        }
    }

    /// The window being left is the likeliest to have changed since its last frame, so
    /// skip the 2 s reuse and start now, overlapping the reveal delay (#145).
    private func recaptureLeavingWindow(_ wid: CGWindowID) {
        guard effective.layoutMode == .windowPreview else { return }
        WindowThumbnailCache.shared.refresh(wid: wid, pixelHeight: currentMetrics.previewThumbHeight * panel.backingScaleFactor)
    }

    private func reveal() {
        guard phase == .primed else { return }
        // Backstop for the dropped-release race (see schedulePrimedReveal): if the
        // hold modifier came up during the primed delay and the tap missed it,
        // commit the primed pick instead of presenting a panel nothing would
        // dismiss. Cheap — one flags read on the cold reveal path, taken only for
        // the open kinds that gate allows (see the predicate's doc for why gesture,
        // scoped and quick-tap-stay-open sessions are excluded).
        if Self.shouldCommitPrimedOnMissedRelease(
            primedByHeldChord: primedByHeldChord,
            scopedChord: scopedHoldModifierMask != nil,
            quickReleaseParksSticky: quickReleaseParksSticky
        ), holdReleaseAlreadyMissed() {
            commit()
            return
        }
        tabDrillHint = nil
        mru.syncFrontmost()
        // Remember who was frontmost so `cancel()` can restore them — captured
        // before `panel.present()` activates us (which it does so the server
        // renders the glass backdrop active). Ignore us as the "previous" app.
        let front = NSWorkspace.shared.frontmostApplication
        previousFrontmostApp = (front?.pid == getpid()) ? nil : front
        // Capture the user's current window for window-management chords, which
        // act on the window focused when the switcher opened (not the highlighted
        // row), for the whole open session. Prefer what `prefetchOpenFocusedWindow()`
        // resolved off-main during the primed delay.
        //
        // If that hasn't landed, do NOT fall back to a synchronous AX read here:
        // `Activator.focusedWindow` blocks up to its 0.25s messaging timeout on a
        // busy or cold frontmost app, and on the reveal critical path that is the
        // main source of variable "switcher appears late" latency (App Nap was
        // only part of it). Resolve it off-main instead and assign when it lands —
        // WM chords only fire on later user input, by which time it's ready (and
        // they no-op gracefully if not). `front` is the real frontmost captured
        // above, before `panel.present()` makes our key panel frontmost.
        openFocusedWindow = prefetchedFocusedWindow
        openFocusedWindowTitle = prefetchedFocusedWindowTitle
        prefetchedFocusedWindow = nil
        prefetchedFocusedWindowTitle = ""
        // The user's app, us excluded — `previousFrontmostApp` above already
        // applied that filter. Our own panel/settings windows say nothing about
        // which display the user was working on.
        let userPid = previousFrontmostApp?.pid
        // Adopt the prefetched screen only if the live mode still wants the signal
        // it was captured from: the display mode (or, rarely, the separate-Spaces
        // setting behind it) can change during the primed delay, and a screen
        // resolved from the other signal is not a usable answer for this one. Both
        // cases leave `openTargetScreen` nil and re-capture below so the live mode
        // wins.
        let revealNeed = captureNeed
        openTargetScreen = prefetchedTarget.flatMap { $0.need == revealNeed ? $0.screen : nil }
        prefetchedTarget = nil
        _ = syncFocusedBrowserTabIndex()
        if revealNeed != .live, openTargetScreen == nil, let capturedWindow = openFocusedWindow {
            focusedWindowCaptureGen &+= 1
            let gen = focusedWindowCaptureGen
            DispatchQueue.global(qos: .userInteractive).async {
                let target = Self.captureTarget(revealNeed,
                                                bounds: Activator.scanPlacement(of: capturedWindow).bounds,
                                                pid: userPid)
                DispatchQueue.main.async { [weak self] in
                    guard let self, gen == self.focusedWindowCaptureGen, self.phase == .visible else { return }
                    self.adoptLateTargetScreen(target)
                }
            }
        }
        if openFocusedWindow == nil, let pid = userPid {
            focusedWindowCaptureGen &+= 1
            let gen = focusedWindowCaptureGen
            DispatchQueue.global(qos: .userInteractive).async {
                let window = Activator.focusedWindow(pid: pid)
                let placement = window.map(Activator.scanPlacement(of:))
                let title = placement?.title ?? ""
                let target = Self.captureTarget(revealNeed, bounds: placement?.bounds, pid: pid)
                let wid = window.map { PrivateAPI.cgWindowId(of: $0) } ?? 0
                let isStandard = placement?.isStandard ?? false
                DispatchQueue.main.async { [weak self] in
                    guard let self, gen == self.focusedWindowCaptureGen else { return }
                    // Same MRU self-heal as the primed prefetch (#85) — this
                    // branch serves gesture/scoped opens, which skip it.
                    if wid != 0, self.phase != .idle {
                        self.windowMRU.noteChordAnchor(pid: pid, wid: wid, isStandard: isStandard)
                        self.recaptureLeavingWindow(wid)
                    }
                    // Ahead of the window-capture guard on purpose: which display
                    // the app occupies is still the right answer even if something
                    // else claimed `openFocusedWindow` first, and this applies its
                    // own visible/age guards.
                    self.adoptLateTargetScreen(target)
                    guard self.phase == .visible, self.openFocusedWindow == nil else { return }
                    self.openFocusedWindow = window
                    self.openFocusedWindowTitle = title
                    // MRU re-ranks on the focused tab even when its index is unchanged;
                    // rowsDifferVisibly compares identity, so an unforced pass catches it.
                    if let sync = self.syncFocusedBrowserTabIndex(), sync.changed || self.browserTabMRUActive {
                        self.reExpandBrowserTabs(force: sync.changed)
                    }
                }
            }
        }
        refreshAuxiliaryIndicators()

        if windowsOnlyMode, let pid = windowsOnlyPid {
            revealWindowsOnly(pid: pid)
            return
        }

        revealGeneration &+= 1
        let gen = revealGeneration

        let snapshotApps = primedApps
        let targetIdx = primedIndex
        let targetPid = snapshotApps.indices.contains(targetIdx)
            ? snapshotApps[targetIdx].pid : nil

        // Scoped-shortcut open: narrow BEFORE the applications-only collapse —
        // matching `applyFullSnapshot` — so each app's representative row is
        // elected from the scoped set. Collapsing first could pick an off-scope
        // window (e.g. another Space's) that the scope filter then drops,
        // hiding the app until the 250ms refresh re-added it. Warm rows only —
        // cold placeholder rows have no windows yet, so `applyFullSnapshot`
        // applies the scope once the real scan lands. nil scope (normal ⌘Tab)
        // leaves rows untouched.
        var sortedRows = applyPerAppWindowMRU(applyWindowMRUSort(
            Log.reveal.withIntervalSignpost("catalog.rows") { cache.rows(orderedBy: mru.order, filter: activeFilterConfig) }
        ))
        let hadCachedRows = !sortedRows.isEmpty
        if let scope = activeScope, hadCachedRows {
            sortedRows = scopeFiltered(sortedRows, scope: scope)
        }
        let cachedRows = applyApplicationsOnly(sortedRows)
        if !cachedRows.isEmpty {
            baseRows = cachedRows
            rows = baseRows
            labels = baseLabels
            if activeScope != nil {
                // Scoped opens anchor at the top of the narrowed set (the MRU/pid
                // anchors below were computed pre-scope). When the current window
                // leads it, start one past — releasing the modifier then lands on
                // the previous in-scope window instead of re-activating the
                // current one, like ⌘Tab (#130).
                index = Self.scopedInitialIndex(
                    firstRowPid: rows.first?.pid, frontPid: scopeFrontPid, count: rows.count)
            } else if effective.sortOrder == .mruWindows {
                // Window-level list: `primedStepDelta` counts taps from the current window.
                index = primedRecencyIndex(in: rows)
            } else if let pid = eligiblePrimedApp(in: cachedRows, scope: activeFilterConfig?.spaceScope ?? Preferences.storedSpaceScope(.standard))?.pid ?? targetPid,
                      let match = rows.firstIndex(where: { $0.pid == pid }) {
                // Space remap, as commit() does, so a held panel selects the app a quick tap would.
                index = match
            } else {
                index = 0
            }
        } else if hadCachedRows || cache.hasCompletedFullScan {
            // Zero rows out of an already-scanned cache normally means the filters
            // legitimately hide everything — e.g. only a windowless Finder is
            // running and its default when-no-windows exception drops it, or
            // an active scope matched nothing windowed in a warm cache.
            // Present the empty state directly (#31): placeholder rows would
            // only flash, since the background snapshot comes back just as
            // empty and clears them a few frames later. A genuinely cold
            // cache (no scan yet) still takes the placeholder path below.
            baseRows = []
            rows = []
            labels = []
            index = 0
            // Rebuild event coverage only when the raw cache violates its invariant.
            if cache.looksEmptyButAppsRunning {
                Log.switcher.error("Catalog empty while apps running — rebuilding observers and refreshing")
                cache.recoverEmptyCatalog { [weak self] in
                    guard let self, gen == self.revealGeneration else { return }
                    let fresh = self.cache.rows(orderedBy: self.mru.order, filter: self.activeFilterConfig)
                    self.applyFullSnapshot(fresh, anchorPid: targetPid)
                }
            }
        } else {
            baseRows = snapshotApps.map { app in
                SwitcherRow(
                    app: app,
                    window: nil,
                    windowTitle: "",
                    isMinimized: false,
                    isPlaceholder: true
                )
            }
            rows = baseRows
            labels = baseLabels
            index = max(0, min(targetIdx, rows.count - 1))
        }
        // Expand inline browser-tab rows from the persisted per-session cache so a
        // re-open shows tabs immediately instead of windows-then-flicker. The
        // background re-scan re-derives its collapsed source from `baseRows`.
        // Resolve the active tab first: it decides which tab row is marked active,
        // and that row is the one whose tile shows the window's frame.
        syncFocusedBrowserTabIndex()
        let expandedAtReveal = applyBrowserTabMRU(expandBrowserTabs(baseRows))
        if browserTabMRUActive, effective.sortOrder == .mruWindows {
            // Tab-MRU reorders the expanded rows by unified tab+window recency; step
            // from the current tab by `primedStepDelta` exactly like the window sort.
            // Rebuild unconditionally — the order can change
            // even when no browser expanded (windows re-rank by their .window keys).
            baseRows = expandedAtReveal
            rows = baseRows
            labels = baseLabels
            index = primedRecencyIndex(in: rows)
        } else if Self.rowsDifferVisibly(expandedAtReveal, baseRows) {
            // Window-level mode anchors on the selected *window*; matching by pid
            // would snap a non-first window back to its app's first row. Preserve
            // it by row identity instead. App-grouped modes keep the pid anchor.
            let inWindowMode = effective.sortOrder == .mruWindows
            let windowKey = inWindowMode ? selectionKey() : nil
            let selectedPid = rows.indices.contains(index) ? rows[index].pid : targetPid
            // The stepped-to window's element, so a browser window whose AX title
            // didn't survive expansion (Chrome's " — <browser>" suffix, trimmed
            // whitespace, a duplicate title) lands on its active tab instead of the
            // pid match's first row, i.e. tab 1 (#39). Window mode only — app-grouped
            // modes intentionally keep the pid anchor.
            let selectedWindow = (inWindowMode && rows.indices.contains(index)) ? rows[index].window : nil
            baseRows = expandedAtReveal
            rows = baseRows
            labels = baseLabels
            if let windowKey, let match = rows.firstIndex(where: { keyMatches($0, windowKey) }) {
                index = match
            } else if let win = selectedWindow,
                      let active = browserTabsCache[AXRef(element: win)]?.activeIndex,
                      let match = Self.activeBrowserTabIndex(in: rows, window: AXRef(element: win), activeTabIndex: active) {
                index = match
            } else if let pid = selectedPid, let match = rows.firstIndex(where: { $0.pid == pid }) {
                index = match
            } else {
                index = max(0, min(index, rows.count - 1))
            }
        }
        // Empty rows no longer cancel: the panel presents with the view's
        // "No open windows" empty state instead of flashing away (#31). This
        // also covers a scoped open whose filter matches nothing.

        placeHandoffRow()
        syncActiveQuickJumpLetters()
        let sessionScreen = resolveSessionScreen()
        preparePanels(on: sessionScreen)
        currentMetrics = makeMetrics()
        eachSwitcher {
            $0.configure(rows: rows, labels: displayLabels, selectedIndex: index, metrics: currentMetrics, effective: effective, highlightPrefix: letterBuffer)
        }
        relistWindowShelf()
        presentPanels()
        phase = .visible
        cache.setPanelVisible(true)
        dockBadgeObserver.start(enabled: readsDock)
        // Inline browser-tab mode: start scanning the visible browser windows'
        // tabs now so the rows expand as soon as Apple Events answers. Self-
        // guards on the pref; a no-op on the cold (placeholder) branch since
        // those rows carry no windows yet — the post-scan apply kicks it again.
        // Forced: a reveal must reflect tabs opened/closed in the last few
        // seconds, so it bypasses the per-window TTL (the 0.4 s forced-scan
        // rate limit still bounds osascript spawns on rapid re-opens).
        scheduleBrowserTabExpansion(force: true)

        if !cache.hasCompletedFullScan {
            // Reuse the startup scan already in flight. Warm reveals are served
            // entirely by the observer-fed cache and perform no full AX sweep.
            cache.scheduleFullRefresh { [weak self] in
                guard let self, gen == self.revealGeneration else { return }
                let fresh = self.cache.rows(orderedBy: self.mru.order, filter: self.activeFilterConfig)
                self.applyFullSnapshot(fresh, anchorPid: targetPid)
            }
        }

        // Fast-tap rescue: ⌘ may have been released during reveal()'s own run —
        // after the pre-present holdReleaseAlreadyMissed() guard but before `.visible`
        // armed the tap's `.releaseCmd` delivery, so the tap dropped the release and
        // nothing dismisses the panel until the 0.2s visibleReleaseBackstop tick.
        // Honour it now so a quick tap commits instantly instead of leaving the
        // switcher on screen (#39). Held-chord only — gesture opens set
        // primedByHeldChord=false and never release-commit; a still-held modifier is a no-op
        // so a user mid-browse is never committed out from under. commit() bumps
        // revealGeneration, so the refresh scheduled just above drops on its guard.
        if primedByHeldChord, holdReleaseAlreadyMissed() { handleModifierRelease() }
    }

    /// Audio-playing pids (CoreAudio) and the Dock's unread badges and Handoff
    /// item (the Dock's AX tree) all come from synchronous system queries that
    /// don't belong on the reveal critical path. Run them on a background queue
    /// and repaint when they land: the panel shows instantly with the previous
    /// snapshot (or nothing on a cold first reveal) and patches the rest in
    /// within a few ms.
    private func refreshAuxiliaryIndicators() {
        let wantsBadges = effective.showUnreadBadges
        let wantsDock = readsDock
        if !wantsDock { DockBadgeReader.shared.clear() } else if !wantsBadges { DockBadgeReader.shared.clearBadges() }
        let scanDock = wantsDock && DockBadgeReader.shared.shouldRefresh()
        let installedAppURLs = handoffInstalledAppURLs()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let pids = AudioActivityMonitor.snapshot()
            let dock = scanDock ? DockBadgeReader.snapshot(installedAppURLs: installedAppURLs) : nil
            DispatchQueue.main.async {
                AudioActivityMonitor.shared.apply(pids)
                // A scan landing after a Handoff commit would bring back the item `openHandoff` dropped.
                guard let self, self.phase == .visible else { return }
                if let dock { DockBadgeReader.shared.apply(dock, keepBadges: wantsBadges) }
                self.refreshDisplay()
            }
        }
    }

    private var handoffEnabled: Bool { Preferences.shared.handoffPlacement != .off }

    /// The Dock scan serves unread badges and, on an unscoped panel, the Handoff row.
    private var readsDock: Bool {
        effective.showUnreadBadges || (activeScope == nil && handoffEnabled)
    }

    /// Installed apps by display name for resolving a Handoff app missing from the
    /// Dock. Only an empty index is built here: a ~150-bundle rescan every 120 s of
    /// switching costs more than missing an app installed since.
    private func handoffInstalledAppURLs() -> [String: URL] {
        guard handoffEnabled else { return [:] }
        if InstalledAppsIndex.shared.urlsByName.isEmpty { InstalledAppsIndex.shared.ensureFresh() }
        return InstalledAppsIndex.shared.urlsByName
    }

    private func revealWindowsOnly(pid: pid_t) {
        revealGeneration &+= 1
        let gen = revealGeneration

        let cached = cache.rows(orderedBy: mru.order, filter: activeFilterConfig).filter { $0.pid == pid }
        if !cached.isEmpty {
            guard cached.contains(where: { $0.window != nil }) else { cancel(); return }
            presentWindowsOnly(cached, pid: pid)
            scheduleWindowsOnlyRefresh(pid: pid, gen: gen)
        } else if cache.hasCompletedFullScan {
            cancel()
        } else {
            // The startup scan is already running. Attach to it instead of
            // launching a duplicate full-system AX enumeration.
            cache.scheduleFullRefresh { [weak self] in
                guard let self, gen == self.revealGeneration, self.phase == .primed else { return }
                let fresh = self.cache.rows(orderedBy: self.mru.order, filter: self.activeFilterConfig).filter { $0.pid == pid }
                guard fresh.contains(where: { $0.window != nil }) else { self.cancel(); return }
                self.presentWindowsOnly(fresh, pid: pid)
            }
        }
    }

    private func presentWindowsOnly(_ filtered: [SwitcherRow], pid: pid_t) {
        let sorted = windowMRU.sortRows(filtered, forPid: pid)
        let count = sorted.count
        let delta = windowsOnlyPrimedDelta
        let collapsedIndex = count > 0 ? ((delta % count) + count) % count : 0
        let selectedRow = sorted.indices.contains(collapsedIndex) ? sorted[collapsedIndex] : nil

        syncFocusedBrowserTabIndex()
        baseRows = applyBrowserTabMRU(expandBrowserTabs(sorted))
        rows = baseRows
        labels = baseLabels
        index = selectedRow.flatMap {
            Self.windowSelectionIndex(in: rows, selected: $0)
        } ?? (rows.isEmpty ? 0 : max(0, min(collapsedIndex, rows.count - 1)))

        syncActiveQuickJumpLetters()
        let sessionScreen = resolveSessionScreen()
        preparePanels(on: sessionScreen)
        currentMetrics = makeMetrics()
        eachSwitcher {
            $0.configure(rows: rows, labels: displayLabels, selectedIndex: index, metrics: currentMetrics, effective: effective, highlightPrefix: letterBuffer)
        }
        relistWindowShelf()
        presentPanels()
        phase = .visible
        cache.setPanelVisible(true)
        dockBadgeObserver.start(enabled: effective.showUnreadBadges)
        // Forced for the same reason as the apps-mode reveal: fresh tab state
        // on open, TTL bypassed, bounded by the forced-scan rate limit.
        scheduleBrowserTabExpansion(force: true)
    }

    private func scheduleWindowsOnlyRefresh(pid: pid_t, gen: UInt64) {
        guard !cache.hasCompletedFullScan else { return }
        cache.scheduleFullRefresh { [weak self] in
            guard let self, gen == self.revealGeneration else { return }
            let fresh = self.cache.rows(orderedBy: self.mru.order, filter: self.activeFilterConfig).filter { $0.pid == pid }
            self.applyWindowsOnlySnapshot(fresh)
        }
    }

    private func applyWindowsOnlySnapshot(_ fresh: [SwitcherRow]) {
        guard phase == .visible, windowsOnlyMode else { return }
        if fresh.isEmpty { cancel(); return }
        let sorted = windowsOnlyPid.map { windowMRU.sortRows(fresh, forPid: $0) } ?? fresh
        baseRows = applyBrowserTabMRU(expandBrowserTabs(sorted))
        refreshDisplay()
        scheduleBrowserTabExpansion()
    }

    /// Apply the flat cross-app window-recency sort when `.mruWindows` is the
    /// active order; a no-op otherwise so the default ⌘Tab path stays untouched.
    /// Runs after hide/scope filtering and before browser-tab expansion, so tabs
    /// inherit their parent window's global rank and move together as a block.
    ///
    /// The recency sort reorders the whole list, discarding the pin-to-front
    /// ordering `filteredRows` applied upstream, so re-pin afterwards: pinned
    /// apps stay at the front and their windows keep recency order within the
    /// pin block (the partition is stable on offset).
    private func applyWindowMRUSort(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard effective.sortOrder == .mruWindows else { return rows }
        // Re-base onto a frontmost-independent order before the recency sort.
        // The incoming rows are app-MRU ordered, so the *currently active* app's
        // windows lead the list; windows the tracker has never seen would then
        // inherit that lead and reshuffle every time you switch apps — switching
        // to a window of a different app would lift all of that app's other
        // windows above the windows you never touched. Group by pid (stable for
        // an app's lifetime) so never-focused windows keep a fixed home; only the
        // windows you actually focus move, floated to the top by recency in
        // `sortRowsGlobally` independent of this baseline.
        let stable = rows.enumerated().sorted {
            let l = $0.element.pid ?? 0, r = $1.element.pid ?? 0
            return l != r ? l < r : $0.offset < $1.offset
        }.map(\.element)
        // The recency sort interleaves windows of hidden/windowless apps among the
        // active ones, discarding the status bucketing the default `.mru` sort
        // applies. Re-apply it as a STABLE sort so hidden/windowless/minimized rows
        // sink to the end (matching `.mru` and the rest of the app) while recency
        // order is preserved within each bucket. Then re-pin.
        let ranked = windowMRU.sortRowsGlobally(stable)
        let sinkHiddenApps = Preferences.shared.sinkHiddenApps
        let sinkMinimized = Preferences.shared.sinkMinimizedWindows
        let bucketed = ranked.enumerated()
            .sorted { lhs, rhs in
                let lp = AppCatalogCache.statusPriority(lhs.element, sinkHiddenApps: sinkHiddenApps, sinkMinimizedWindows: sinkMinimized)
                let rp = AppCatalogCache.statusPriority(rhs.element, sinkHiddenApps: sinkHiddenApps, sinkMinimizedWindows: sinkMinimized)
                return lp != rp ? lp < rp : lhs.offset < rhs.offset
            }
            .map(\.element)
        return CatalogFilter.pinnedToFront(bucketed, Preferences.shared.pinnedBundleIDs)
    }

    /// App-grouped sorts only: re-order each app's window rows by per-app
    /// window recency, so the row an app entry leads with — the one the pid
    /// anchor selects and an app commit activates — is the app's most recently
    /// used window rather than the AX scan order (#83, #30). (`collapseToApplications`
    /// then elects that run's first *visible* window, which differs from the
    /// leading row only when `sinkMinimizedWindows` is on.) `.mruWindows` ranks
    /// every window globally instead, so it must pass through untouched.
    private func applyPerAppWindowMRU(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard effective.sortOrder != .mruWindows else { return rows }
        return windowMRU.sortRowsWithinAppRuns(rows)
    }

    /// Whether the browser-tab MRU is fully active: the feature on, tabs expanded
    /// (not collapsed to apps), and either recency sort selected. Read live off
    /// the main actor like the other hot-path pref reads.
    private var browserTabMRUActive: Bool {
        browserTabMRUEnabled
            // `browserTabMRUEnabled` gates the *feed* on the global pref, but a
            // per-shortcut override can turn browser-tab expansion off for this
            // panel; if so the rows aren't expanded, so the order must not be
            // consumed (would sort plain window rows by the tab timeline).
            && effective.expandBrowserTabsAsWindows
            && !applicationsCollapseActive
            && (effective.sortOrder == .mru || effective.sortOrder == .mruWindows)
    }

    /// The feature + tab-expansion are on, so the tab MRU should be *fed* (observer,
    /// focus changes, commits) and the timeline kept warm. Distinct from
    /// `browserTabMRUActive`, which additionally requires a recency sort be
    /// selected before that order is *consumed* — feeding under a narrower gate
    /// would leave gaps in the timeline whenever the sort momentarily differs.
    private var browserTabMRUEnabled: Bool {
        Preferences.shared.browserTabMRU && Preferences.shared.expandBrowserTabsAsWindows
    }

    /// Start/stop the always-on browser title observer to match the pref pair.
    private func updateBrowserTabMRUObserver() {
        tabFocusObserver.setEnabled(browserTabMRUEnabled)
    }

    /// Re-order expanded browser tabs within apps under `.mru`, or globally
    /// with ordinary windows under `.mruWindows`. A no-op unless `browserTabMRUActive`. Runs
    /// AFTER `expandBrowserTabs` (unlike `applyWindowMRUSort`, which runs before),
    /// then, under `.mruWindows`, re-buckets status and re-pins exactly like the window
    /// sort so hidden/minimized rows still sink and pinned apps stay at the front.
    ///
    /// When the tab MRU is off, falls back to `sinkInactiveBrowserTabs` so a browser
    /// window's tabs don't flood the front of the window-recency list as one block
    /// (worst with single-window browsers like Arc).
    private func applyBrowserTabMRU(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard browserTabMRUActive else { return sinkInactiveBrowserTabs(rows) }
        let sinkHiddenApps = Preferences.shared.sinkHiddenApps
        let sinkMinimized = Preferences.shared.sinkMinimizedWindows
        let statusPriority = { (row: SwitcherRow) in
            AppCatalogCache.statusPriority(row, sinkHiddenApps: sinkHiddenApps, sinkMinimizedWindows: sinkMinimized)
        }
        if effective.sortOrder == .mru {
            // `.mru` rows arrive bucketed and pinned; reordering only inside each
            // (app, status) slot keeps that, and a second bucketing would not.
            let browserPids = Set(rows.compactMap { row -> pid_t? in
                BrowserTabs.Family.from(bundleID: row.bundleIdentifier) != nil ? row.pid : nil
            })
            return tabMRU.sortRowsWithinApps(rows, browserPids: browserPids, priority: statusPriority)
        }
        let ranked = tabMRU.sortRows(rows)
        let priorities = ranked.map(statusPriority)
        let bucketed = ranked.indices
            .sorted { priorities[$0] != priorities[$1] ? priorities[$0] < priorities[$1] : $0 < $1 }
            .map { ranked[$0] }
        return CatalogFilter.pinnedToFront(bucketed, Preferences.shared.pinnedBundleIDs)
    }

    /// Keep only a browser window's ACTIVE tab at the window's window-recency slot
    /// and sink its inactive tabs to the back, preserving their relative order.
    ///
    /// `applyWindowMRUSort` runs before expansion, so every tab of a window inherits
    /// its parent window's rank and `expandBrowserTabs` drops them in as one
    /// contiguous block. For a single-window browser (Arc bundles every tab into one
    /// window) that block is the entire tab set, so switching to it buries the
    /// previously-used app under every inactive tab — a single ⌘Tab lands on another
    /// Arc tab instead of the prior app. Demoting the inactive tabs restores "only
    /// the current tab up front" and keeps the prior app one step away.
    ///
    /// Scoped to the window-recency sort with tabs expanded (the app-grouped `.mru`
    /// order deliberately keeps an app's tabs together, so it must not sink them).
    /// A window whose active-tab index isn't cached yet stays whole (safe until the
    /// next scan).
    private func sinkInactiveBrowserTabs(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        guard effective.sortOrder == .mruWindows,
              effective.expandBrowserTabsAsWindows,
              !applicationsCollapseActive else { return rows }
        return Self.sinkInactiveBrowserTabs(
            rows,
            activeIndexFor: { [browserTabsCache] in browserTabsCache[$0]?.activeIndex },
            pinnedIDs: Preferences.shared.pinnedBundleIDs,
            sinkHiddenApps: Preferences.shared.sinkHiddenApps,
            sinkMinimizedWindows: Preferences.shared.sinkMinimizedWindows
        )
    }

    /// Static core of `sinkInactiveBrowserTabs` (split out for unit tests). A stable
    /// O(n) partition; if nothing sank, the input is returned untouched. When tabs
    /// did sink, re-bucket by status and re-pin exactly like the tab-MRU branch of
    /// `applyBrowserTabMRU`: a sunk (visible) tab must land BEFORE the hidden/
    /// minimized bucket, not behind it, and pinned apps must get the front back —
    /// the pin guarantee outranks the sink. The sink preferences are explicit
    /// (no defaults) so a caller can't silently re-bucket against a different
    /// rule than the catalog just used.
    static func sinkInactiveBrowserTabs(
        _ rows: [SwitcherRow],
        activeIndex: [AXRef: Int],
        pinnedIDs: [String],
        sinkHiddenApps: Bool,
        sinkMinimizedWindows: Bool
    ) -> [SwitcherRow] {
        sinkInactiveBrowserTabs(rows,
                                activeIndexFor: { activeIndex[$0] },
                                pinnedIDs: pinnedIDs,
                                sinkHiddenApps: sinkHiddenApps,
                                sinkMinimizedWindows: sinkMinimizedWindows)
    }

    private static func sinkInactiveBrowserTabs(
        _ rows: [SwitcherRow],
        activeIndexFor: (AXRef) -> Int?,
        pinnedIDs: [String],
        sinkHiddenApps: Bool,
        sinkMinimizedWindows: Bool
    ) -> [SwitcherRow] {
        var active: [SwitcherRow] = []
        var inactive: [SwitcherRow] = []
        active.reserveCapacity(rows.count)
        for row in rows {
            if let bt = row.browserTab, let win = row.window,
               let activeIdx = activeIndexFor(AXRef(element: win)),
               bt.index != activeIdx {
                inactive.append(row)
            } else {
                active.append(row)
            }
        }
        guard !inactive.isEmpty else { return rows }
        let bucketed = (active + inactive).enumerated()
            .sorted { lhs, rhs in
                let lp = AppCatalogCache.statusPriority(lhs.element, sinkHiddenApps: sinkHiddenApps, sinkMinimizedWindows: sinkMinimizedWindows)
                let rp = AppCatalogCache.statusPriority(rhs.element, sinkHiddenApps: sinkHiddenApps, sinkMinimizedWindows: sinkMinimizedWindows)
                return lp != rp ? lp < rp : lhs.offset < rhs.offset
            }
            .map(\.element)
        return CatalogFilter.pinnedToFront(bucketed, pinnedIDs)
    }

    private func applyFullSnapshot(_ fresh: [SwitcherRow], anchorPid: pid_t?) {
        guard phase == .visible else { return }
        if fresh.isEmpty {
            // Distinguish "opened onto nothing" from "had windows, lost the
            // last one". If the panel is still showing placeholder rows (a cold
            // reveal whose background scan just resolved to empty), settle into
            // the empty state instead of flashing away (#31). If it was showing
            // real rows, the user/window-server just closed the last window —
            // dismiss the panel. refreshDisplay still appends recently-closed
            // rows, so those remain reopenable from the empty panel — and a
            // panel showing only reopen or Handoff rows IS the empty state, so it must
            // not count as "had real rows" and self-cancel on the next
            // empty refresh.
            if rows.allSatisfy({ $0.isPlaceholder || $0.isRecentlyClosed || $0.handoff != nil }) {
                baseRows = []
                refreshDisplay(anchorPid: anchorPid)
            } else {
                cancel()
            }
            return
        }

        // Drop apps being quit so a background refresh doesn't re-add one as a
        // windowless row during its death gap (see `quittingPids`).
        var next = filterQuitting(fresh)
        // Scoped open: narrow the refreshed snapshot the same way the reveal did.
        // If the scope empties it, keep the current rows rather than cancelling —
        // a transient empty refresh shouldn't tear the panel down.
        if let scope = activeScope {
            next = scopeFiltered(next, scope: scope)
            if next.isEmpty { return }
        }

        // `refreshDisplay` preserves the user's current selection by identity so
        // a Tab press landing between reveal-from-cache and this
        // background-refreshed apply isn't reverted to the originally-primed
        // app, falling back to `anchorPid` only if the row is gone.
        // Re-expand inline browser-tab rows from the (warm) per-session cache so a
        // background refresh doesn't visibly collapse them back to one row; then
        // scan any browser window that newly appeared. Collapse to one row per app
        // AFTER the window-MRU sort — matching `reveal()` — so the representative
        // window each app keeps is identical across the reveal→refresh transition.
        baseRows = applyBrowserTabMRU(expandBrowserTabs(applyApplicationsOnly(applyPerAppWindowMRU(applyWindowMRUSort(next)))))
        refreshDisplay(anchorPid: anchorPid)
        scheduleBrowserTabExpansion()
    }

    /// Per-pid coalescing of focused-window resolves: a burst of focus-change
    /// notifications for the same app collapses to one off-main AX read, and a
    /// change arriving mid-flight re-runs one resolve so the newest focused
    /// window is never dropped (#85).
    private var focusSync = FocusSyncCoalescer()
    /// Identity token for the currently running AX resolve of each pid. A
    /// terminate notification removes the token without disturbing the
    /// coalescer's in-flight slot; when the stale resolve lands it drains that
    /// slot, skips its result, and starts a latched post-relaunch resolve if one
    /// arrived meanwhile.
    private var focusSyncTokens: [pid_t: UInt64] = [:]
    private var nextFocusSyncToken: UInt64 = 0

    /// React to a focus change without blocking the main thread: resolve the
    /// pid's focused window off-main (the AX query can stall on an unresponsive
    /// app), then bump the window MRU on main. Coalesced per pid.
    /// An empty resolve for the frontmost app is re-asked on FocusResolveRetry.delays.
    private func handleFocusChange(pid: pid_t, attempt: Int = 0) {
        guard focusSync.begin(pid) else { return }
        nextFocusSyncToken &+= 1
        if nextFocusSyncToken == 0 { nextFocusSyncToken = 1 }
        let token = nextFocusSyncToken
        focusSyncTokens[pid] = token
        // Feed the unified tab MRU too when the feature is on: an app/window switch
        // (including to/from a browser) is part of the same recency timeline as
        // in-browser tab switches (#39). Browsers key by (wid, active-tab title), so
        // resolve the title in the same off-main pass; others key by wid alone.
        let feedTabMRU = browserTabMRUEnabled
        let isBrowser = feedTabMRU
            && BrowserTabs.Family.from(bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) != nil
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let info = isBrowser ? BrowserTabFocusObserver.focusedWindowInfo(pid: pid) : nil
            let focused = info.map { (wid: $0.wid, isStandard: $0.isStandard) } ?? WindowMRUTracker.focusedWindow(pid: pid)
            let wid = focused.wid
            DispatchQueue.main.async {
                guard let self else { return }
                let isCurrent = !self.didShutdown && self.focusSyncTokens[pid] == token
                if isCurrent {
                    self.focusSyncTokens.removeValue(forKey: pid)
                    let isFrontmost = NSWorkspace.shared.frontmostApplication?.pid == pid
                    let mayBump = FocusResolveRetry.mayBump(attempt: attempt, resolved: wid != 0, isFrontmost: isFrontmost)
                    // The switcher panel is no window to return to; ranking it would put it ahead of the user's own.
                    let isOwnPanel = pid == getpid() && (Int(wid) == self.panel.windowNumber || self.mirrors.contains { $0.panel.windowNumber == Int(wid) })
                    if mayBump, !isOwnPanel {
                        self.windowMRU.noteFocus(pid: pid, wid: wid, isFrontmost: isFrontmost, isStandard: focused.isStandard)
                        if isFrontmost, wid != 0, self.effective.layoutMode == .windowPreview {
                            WindowThumbnailCache.shared.scheduleWarmCapture(
                                wid: wid,
                                pixelHeight: self.currentMetrics.previewThumbHeight * self.panel.backingScaleFactor
                            )
                        }
                    }
                    self.focusResolveRetries.removeValue(forKey: pid)?.cancel()
                    if let delay = FocusResolveRetry.delay(afterAttempt: attempt, resolved: wid != 0, isFrontmost: isFrontmost) {
                        self.scheduleFocusResolveRetry(pid: pid, attempt: attempt, delay: delay)
                    }
                    if feedTabMRU, mayBump {
                        if isBrowser, let title = info?.title,
                           !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.tabMRU.bump(BrowserTabMRUTracker.tabKey(wid: wid, title: title))
                        } else if !isBrowser {
                            self.tabMRU.bump(.window(wid))
                        }
                    }
                }
                if self.focusSync.finish(pid), !self.didShutdown {
                    self.handleFocusChange(pid: pid)
                }
            }
        }
    }

    /// One pending re-ask per pid: activation and AX focus both land empty for a hung app.
    private var focusResolveRetries: [pid_t: DispatchWorkItem] = [:]

    private func scheduleFocusResolveRetry(pid: pid_t, attempt: Int, delay: TimeInterval) {
        Log.mru.debug("focus resolve empty pid=\(pid, privacy: .public) attempt=\(attempt, privacy: .public)")
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.focusResolveRetries.removeValue(forKey: pid)
            guard !self.didShutdown,
                  NSWorkspace.shared.frontmostApplication?.pid == pid else { return }
            self.handleFocusChange(pid: pid, attempt: attempt + 1)
        }
        focusResolveRetries[pid] = retry
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private var visibleTitleRefreshScheduled = false

    /// Coalesce title-change notifications that arrive while the panel is open
    /// into a single refresh after a short settle, so a burst (a page loading,
    /// a terminal scrolling) costs one pass rather than dozens.
    ///
    /// Deliberately does NOT trigger a full catalog re-scan: it only re-reads
    /// the `kAXTitleAttribute` of the windows already on screen (off-main, since
    /// the read can stall), then patches just those rows. A background browser
    /// churning titles can't drag the whole app into repeated full scans.
    private func scheduleVisibleTitleRefresh() {
        guard phase == .visible, !visibleTitleRefreshScheduled else { return }
        visibleTitleRefreshScheduled = true
        let gen = revealGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + titleRefreshDebounce) { [weak self] in
            guard let self else { return }
            self.visibleTitleRefreshScheduled = false
            guard self.phase == .visible, gen == self.revealGeneration else { return }
            // A browser window's title changes when its tabs are opened/closed/
            // switched, so reuse this title-change signal to re-scan its tabs
            // immediately — the event-driven path that keeps the inline tab rows
            // in near-instant sync with the browser without any idle polling.
            // Self-filters to browser windows and is rate-limited, so calling it
            // on every visible title change is cheap.
            self.scheduleBrowserTabExpansion(force: true)
            let windows = self.baseRows.compactMap(\.window)
            guard !windows.isEmpty else { return }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var titles: [AXRef: String] = [:]
                for w in windows {
                    AXUIElementSetMessagingTimeout(w, 0.05)
                    var v: AnyObject?
                    if AXUIElementCopyAttributeValue(w, kAXTitleAttribute as CFString, &v) == .success,
                       let t = v as? String {
                        titles[AXRef(element: w)] = t.isEmpty ? WindowEnumerator.contentTitle(of: w, timeout: 0.05) : t
                    }
                }
                DispatchQueue.main.async {
                    guard let self, gen == self.revealGeneration, self.phase == .visible else { return }
                    var changed = false
                    let patched = self.baseRows.map { row -> SwitcherRow in
                        // Skip inline browser-tab rows: they all share the parent
                        // browser window, whose AX title is just the *active* tab —
                        // patching here would stamp that one title (e.g. "New Tab")
                        // onto every tab row. Their per-tab titles come from the
                        // AppleScript scan (`browserTabsCache`) instead.
                        guard row.browserTab == nil,
                              let w = row.window,
                              let t = titles[AXRef(element: w)],
                              t != row.windowTitle else { return row }
                        changed = true
                        return row.withWindowTitle(t)
                    }
                    guard changed else { return }
                    self.baseRows = patched
                    self.refreshDisplay()
                }
            }
        }
    }

    /// A Dock badge or the Handoff item changed while the panel is open (signalled
    /// by `DockBadgeObserver`, already debounced). Re-read the Dock off-main —
    /// the read AX-scrapes the Dock tree — then repaint: the item views pull the
    /// fresh count from `DockBadgeReader.shared.badge(forBundleID:)` on each
    /// `configure`, and `refreshDisplay` re-places the Handoff row. Generation- and
    /// visibility-guarded so a scan landing after the panel closed is dropped.
    private func scheduleVisibleBadgeRefresh() {
        guard phase == .visible, readsDock else { return }
        let wantsBadges = effective.showUnreadBadges
        let gen = revealGeneration
        let installedAppURLs = handoffInstalledAppURLs()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let dock = DockBadgeReader.snapshot(installedAppURLs: installedAppURLs)
            DispatchQueue.main.async {
                guard let self, gen == self.revealGeneration, self.phase == .visible else { return }
                // Only repaint when something actually changed — the live poll calls
                // this on an interval, so an unchanged scan must not re-render rows.
                if DockBadgeReader.shared.apply(dock, keepBadges: wantsBadges) {
                    self.refreshDisplay()
                }
            }
        }
    }

    // MARK: - Inline browser-tab expansion

    /// Replace each browser-family window row with one row per tab, using titles
    /// already resolved in `browserTabsCache`. Rows whose tabs aren't cached yet
    /// stay collapsed until the background scan lands. Already-expanded tab rows
    /// pass through untouched, so re-applying is idempotent. No-op (returns the
    /// input) when the pref is off — pure, no AX.
    private func expandBrowserTabs(_ source: [SwitcherRow]) -> [SwitcherRow] {
        // Applications-only mode collapses to one row per app; re-expanding a
        // browser into per-tab rows would defeat it, so leave the rows untouched.
        guard effective.expandBrowserTabsAsWindows,
              !applicationsCollapseActive else { return source }
        let grouped = appCollapseScope ? effective.groupedBundleIDs : []
        if browserTabMRUActive {
            return expandBrowserTabsByRecency(source, limit: Preferences.shared.browserTabRowLimit, keepingWhole: grouped)
        }
        return expandBrowserTabsCore(source, limit: Preferences.shared.browserTabRowLimit, keepingWhole: grouped)
    }

    /// MRU chooses from every eligible cached window before applying the browser's
    /// quota. Only the selected indices become full rows; no AX or Apple Events.
    private func expandBrowserTabsByRecency(_ source: [SwitcherRow], limit: Int, keepingWhole: Set<String>) -> [SwitcherRow] {
        var windows: [BrowserTabSelection.Window] = []
        var offsets: [Int: Int] = [:]
        let focused = openFocusedWindow ?? prefetchedFocusedWindow
        let focusedTitle = openFocusedWindow != nil ? openFocusedWindowTitle : prefetchedFocusedWindowTitle
        let sinkHidden = Preferences.shared.sinkHiddenApps
        let sinkMinimized = Preferences.shared.sinkMinimizedWindows
        for (offset, row) in source.enumerated() {
            guard row.browserTab == nil, let window = row.window, let pid = row.pid,
                  BrowserTabs.Family.from(bundleID: row.bundleIdentifier) != nil,
                  !keepingWhole.contains(row.bundleIdentifier ?? ""),
                  let cached = browserTabsCache[AXRef(element: window)], !cached.tabs.isEmpty else { continue }
            let focusedIndex = focused.map { CFEqual($0, window) } == true
                ? Self.activeBrowserTabIndex(tabs: cached.tabs, windowTitle: focusedTitle) : nil
            // Self-heal an observer miss using the chord's existing off-main AX
            // capture. A background window's active tab is not a focused tab.
            if let focusedIndex {
                tabMRU.bump(BrowserTabMRUTracker.tabKey(wid: row.cgWindowID, title: cached.tabs[focusedIndex].title))
            }
            offsets[offset] = windows.count
            windows.append(.init(pid: pid, wid: row.cgWindowID, tabs: cached.tabs,
                                 activeIndex: focusedIndex ?? cached.activeIndex,
                                 statusPriority: AppCatalogCache.statusPriority(row, sinkHiddenApps: sinkHidden,
                                                                              sinkMinimizedWindows: sinkMinimized),
                                 focusedIndex: focusedIndex))
        }
        let selected = BrowserTabSelection.select(windows, ranking: tabMRU.ranking(), limit: limit)
        var out: [SwitcherRow] = []
        out.reserveCapacity(source.count)
        for (offset, row) in source.enumerated() {
            guard let windowOffset = offsets[offset] else { out.append(row); continue }
            if let indices = selected.indices[windowOffset] {
                let window = windows[windowOffset]
                out.append(contentsOf: row.browserTabRows(tabs: window.tabs, activeIndex: window.activeIndex, indices: indices))
            } else if selected.fallbackWindows.contains(windowOffset) {
                out.append(row)
            }
        }
        return out
    }

    /// Pref-free expansion: replace each collapsed browser-window row with one
    /// row per tab from `browserTabsCache`, minus `droppingMirroredTabs`. Shared by the always-on
    /// `expandBrowserTabs` path and the transient search expansion. Pure (no AX);
    /// idempotent (already-expanded tab rows pass through untouched).
    /// `limit > 0` caps each window to its `SwitcherRow.visibleTabRange` slice
    /// (#144); the search path passes 0 so typing still finds every tab.
    /// `keepingWhole` lists browsers whose rule groups their windows (#253): their row stays the app's.
    private func expandBrowserTabsCore(_ source: [SwitcherRow], limit: Int = 0, keepingWhole: Set<String> = []) -> [SwitcherRow] {
        var out: [SwitcherRow] = []
        out.reserveCapacity(source.count)
        for row in source {
            // Expand only a still-collapsed (`browserTab == nil`) browser window
            // whose tabs are cached — including a single tab, so the row still
            // gets its favicon (+ source-browser badge, #131) instead of the
            // bare app icon. Anything else — already a tab row, non-browser,
            // uncached, or negative-cached empty — passes through as-is.
            guard row.browserTab == nil,
                  let window = row.window,
                  BrowserTabs.Family.from(bundleID: row.bundleIdentifier) != nil,
                  !keepingWhole.contains(row.bundleIdentifier ?? ""),
                  let cached = browserTabsCache[AXRef(element: window)],
                  !cached.tabs.isEmpty else { out.append(row); continue }
            out.append(contentsOf: row.browserTabRows(
                tabs: cached.tabs,
                activeIndex: cached.activeIndex,
                visible: SwitcherRow.visibleTabRange(
                    count: cached.tabs.count,
                    activeIndex: cached.activeIndex,
                    limit: limit
                )
            ))
        }
        return SwitcherRow.droppingMirroredTabs(out)
    }

    /// Whether the search filter should run over a transiently tab-expanded row
    /// set. Off when the always-expand pref is on with no row limit (`baseRows`
    /// is already fully expanded) or in applications-only mode (collapsed to one
    /// row per app). With a row limit (#144) `baseRows` only holds each window's
    /// capped slice, so search re-expands transiently to reach every tab.
    private var searchUsesExpandedTabs: Bool {
        Preferences.shared.searchExpandsBrowserTabs
            && (!effective.expandBrowserTabsAsWindows || Preferences.shared.browserTabRowLimit > 0 || browserTabMRUActive)
            && !applicationsCollapseActive
    }

    /// Rebuild the transient tab-expanded search set (rows + folded strings) from
    /// `baseRows` if it went stale. Mirrors `ensureBaseFolded`: built once per
    /// `baseRows` change, reused across keystrokes. Collapsing first is a no-op
    /// when `baseRows` holds no tab rows; when it holds a capped expansion, it
    /// restores the parent-window rows so the re-expansion reaches every tab.
    private func ensureSearchExpanded() {
        guard !searchExpandedValid else { return }
        searchExpandedRows = expandBrowserTabsCore(collapsedBrowserSource())
        // A browser's tab rows are contiguous and all carry the same app name, so
        // fold it once per browser instead of once per tab (measured 3.5 ms → 2.2 ms
        // on the main actor for a browser with 1000 tabs).
        var lastApp = ""
        var lastFoldedApp = ""
        searchExpandedFolded = searchExpandedRows.map { row in
            if row.appName != lastApp {
                lastApp = row.appName
                lastFoldedApp = FuzzyMatch.fold(row.appName)
            }
            return (lastFoldedApp, FuzzyMatch.fold(row.windowTitle))
        }
        searchExpandedValid = true
    }

    /// Kick a background Apple Events scan for every collapsed browser window in
    /// `collapsedBrowserSource()`, then splice the results in. Runs off-main (each
    /// `BrowserTabs.tabTitles` is a blocking osascript round-trip) and uses the
    /// name-match path (no raise) so listing tabs never reorders the browser's
    /// windows. Windows with an empty/ambiguous title are skipped — resolving them
    /// would need a raise, which the user would see as the panel silently
    /// shuffling windows. The persisted cache means a re-open already shows tabs;
    /// this re-scan only refreshes entries older than `browserTabsCacheTTL` (or
    /// never fetched), so opening rapidly doesn't re-spawn osascript every time.
    /// MRU uses the complete scoped catalog: a browser-wide quota can exclude
    /// whole windows. The legacy per-window path can still invert `baseRows`.
    /// Neither keeps a second long-lived window array.
    private func collapsedBrowserSource() -> [SwitcherRow] {
        // Cold reveal: placeholders stand in for a catalog that has no rows yet.
        if browserTabMRUActive, !baseRows.contains(where: \.isPlaceholder) {
            // The display quota can omit an entire live window. Recover the
            // complete scoped source from the catalog, never from capped rows;
            // otherwise search cannot find it and a scan prunes its tab cache.
            var source = filterClosedTombstones(
                filterQuitting(cache.rows(orderedBy: mru.order, filter: activeFilterConfig)),
                resolveMissingIDs: false)
            if let scope = activeScope { source = scopeFiltered(source, scope: scope) }
            if windowsOnlyMode, let pid = windowsOnlyPid { source.removeAll { $0.pid != pid } }
            return applyApplicationsOnly(applyPerAppWindowMRU(applyWindowMRUSort(source)))
        }
        guard baseRows.contains(where: { $0.browserTab != nil }) else { return baseRows }
        var out: [SwitcherRow] = []
        out.reserveCapacity(baseRows.count)
        var emitted = Set<AXRef>()
        for row in baseRows {
            guard row.browserTab != nil, let window = row.window else {
                out.append(row); continue
            }
            // One window row per distinct browser window; drop its other tab rows.
            if emitted.insert(AXRef(element: window)).inserted {
                out.append(row.collapsedFromBrowserTab())
            }
        }
        return out
    }

    /// Scan the browser windows in `rows` and refresh `browserTabsCache`, then
    /// re-expand. One batched osascript per browser app (see
    /// `BrowserTabs.allWindowTabs`) instead of one per window. Used for the
    /// reveal-time scan, the pre-roll pre-warm, and event-driven syncs.
    ///
    /// `force` bypasses the per-window TTL (for a title-change event, so a tab
    /// add/close/switch syncs immediately) but is rate-limited by
    /// `forcedBrowserScanMinInterval` so page-load title churn can't spam
    /// osascript. `onDone` runs on the main actor after the cache is updated.
    /// `wantExpansion` lets the transient search-expansion path request a scan
    /// while `expandBrowserTabsAsWindows` is off. It only opens this guard — the
    /// `baseRows`-mutating completion (`reExpandBrowserTabs`) stays wired to the
    /// two pref-guarded callers, never to the search scan.
    private func scanBrowserTabs(
        rows: [SwitcherRow],
        force: Bool,
        wantExpansion: Bool = false,
        onDone: (@MainActor @Sendable () -> Void)? = nil
    ) {
        guard effective.expandBrowserTabsAsWindows || wantExpansion else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if force, now - lastForcedBrowserScanAt < Self.forcedBrowserScanMinInterval { return }

        struct Target { let window: AXUIElement; let title: String; let key: AXRef }
        var byApp: [pid_t: (app: NSRunningApplication, wins: [Target])] = [:]
        var liveKeys = Set<AXRef>()
        for row in rows {
            guard row.browserTab == nil,
                  let window = row.window, let app = row.app,
                  BrowserTabs.Family.from(bundleID: app.bundleIdentifier) != nil,
                  !Self.isOwnProcess(app),
                  !row.windowTitle.isEmpty else { continue }
            let key = AXRef(element: window)
            liveKeys.insert(key)
            if browserTabsFetchInFlight.contains(key) { continue }
            // Skip a window whose cache entry is still fresh (unless forced); fall
            // through when it's missing or older than the TTL so tab add/close shows.
            if !force, let cached = browserTabsCache[key], now - cached.fetchedAt < Self.browserTabsCacheTTL { continue }
            byApp[app.pid, default: (app, [])].wins.append(
                Target(window: window, title: row.windowTitle, key: key)
            )
        }
        // The cache persists across opens, so prune entries for browser windows
        // that are no longer present (closed since last seen) — keeps it bounded
        // to the currently-open browser windows over a long session. Only a full
        // Apps list is authoritative: scoped and windows-only sessions see a row
        // subset, so pruning against either would evict unrelated browser windows.
        if activeScope == nil, !windowsOnlyMode,
           browserTabsCache.contains(where: { !liveKeys.contains($0.key) }) {
            browserTabsCache = browserTabsCache.filter { liveKeys.contains($0.key) }
        }
        guard !byApp.isEmpty else { return }
        if force { lastForcedBrowserScanAt = now }
        for (_, entry) in byApp { for t in entry.wins { browserTabsFetchInFlight.insert(t.key) } }
        let apps = Array(byApp.values)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var fetched: [AXRef: (tabs: [BrowserTabInfo], active: Int)] = [:]
            var faviconRequests: [BrowserFaviconCache.Request] = []
            // Active-tab index per resolved window, so the panel can land a
            // window-MRU step on the tab the user left on rather than tab 1 (#39).
            for entry in apps {
                // A browser window's AX kAXTitleAttribute reflects its ACTIVE TAB,
                // not the AppleScript window title (e.g. Arc reports "Arc" as the
                // window title but the AX title is the active tab's title). Match AX
                // titles against each window's active-tab title first, then the
                // window title, then fall back to a direct 1:1 map for a single
                // window. Titles that aren't unique are left collapsed (cached []).
                let result = BrowserTabs.allWindowTabs(for: entry.app)
                // A scan that hit a script error (Automation denied / timeout) rather
                // than genuinely having no tabs skips negative-caching, so a grant +
                // re-open retries at once (#39). It stays silent: this scan runs on a
                // timer while the panel is open, and a transient hint here would grow
                // and shrink the tab-strip band under the user every few seconds
                // (#171). Settings ▸ Switcher ▸ Tabs ▸ "Browser tab access" is where
                // the missing consent is surfaced and granted.
                if result.failed { continue }
                let perWindow = result.windows
                if let bundleID = entry.app.bundleIdentifier {
                    faviconRequests.append(contentsOf: perWindow.flatMap(\.tabs).map {
                        .init(bundleID: bundleID, url: $0.url)
                    })
                }
                let scriptBounds = perWindow.map(\.bounds)
                var activeCounts: [String: Int] = [:]
                var byActive: [String: (tabs: [BrowserTabInfo], active: Int)] = [:]
                var titleCounts: [String: Int] = [:]
                var byTitle: [String: (tabs: [BrowserTabInfo], active: Int)] = [:]
                for w in perWindow {
                    let activeIdx = w.activeIndex
                    let a = w.tabs.indices.contains(activeIdx)
                        ? w.tabs[activeIdx].title.trimmingCharacters(in: .whitespacesAndNewlines)
                        : ""
                    if !a.isEmpty { activeCounts[a, default: 0] += 1; byActive[a] = (w.tabs, activeIdx) }
                    let t = w.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { titleCounts[t, default: 0] += 1; byTitle[t] = (w.tabs, activeIdx) }
                }
                for t in entry.wins {
                    let k = t.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if activeCounts[k] == 1, let hit = byActive[k] {
                        fetched[t.key] = hit
                    } else if titleCounts[k] == 1, let hit = byTitle[k] {
                        fetched[t.key] = hit
                    } else if let frame = Activator.axBounds(of: t.window, timeout: 0.1),
                              let bi = Self.uniqueBoundsMatch(frame: frame, in: scriptBounds) {
                        // Titles are duplicated (two windows on the same page /
                        // Start Page) or stale (the catalog only tracks titles
                        // while the panel is visible) — fall back to the window's
                        // geometry, which needs no freshness and is near-unique.
                        // Same space as AppleScript `bounds`; the short messaging
                        // timeout keeps a busy browser from stalling this worker.
                        let w = perWindow[bi]
                        fetched[t.key] = (w.tabs, w.activeIndex)
                    } else if perWindow.count == 1 && entry.wins.count == 1 {
                        let only = perWindow[0]
                        fetched[t.key] = (only.tabs, only.activeIndex)
                    } else {
                        // Negative-cache (empty) a missing/ambiguous window so we
                        // don't re-spawn osascript for it every tick this session.
                        fetched[t.key] = ([], 0)
                    }
                }
            }
            BrowserFaviconCache.load(faviconRequests)
            DispatchQueue.main.async {
                guard let self else { return }
                let stamp = ProcessInfo.processInfo.systemUptime
                // Clear in-flight for every dispatched window; cache only the ones we
                // resolved, so a failed app's windows re-scan on the next open.
                for entry in apps { for t in entry.wins { self.browserTabsFetchInFlight.remove(t.key) } }
                for (k, v) in fetched {
                    self.browserTabsCache[k] = CachedBrowserTabs(
                        tabs: v.tabs,
                        activeIndex: v.active,
                        fetchedAt: stamp
                    )
                }
                self.syncFocusedBrowserTabIndex()
                onDone?()
            }
        }
    }

    /// Resolve the focused browser window's active tab and store it back on the
    /// cache. `changed` reports whether the index actually moved: a forced
    /// re-expand rebuilds every row on the reveal hot path, so callers that only
    /// need the marker moved skip it when it didn't.
    @discardableResult
    private func syncFocusedBrowserTabIndex() -> (index: Int, changed: Bool)? {
        guard let focused = openFocusedWindow,
              var cached = browserTabsCache[AXRef(element: focused)],
              let index = Self.activeBrowserTabIndex(
                  tabs: cached.tabs,
                  windowTitle: openFocusedWindowTitle
              ) else { return nil }
        guard cached.activeIndex != index else { return (index, false) }
        cached.activeIndex = index
        browserTabsCache[AXRef(element: focused)] = cached
        return (index, true)
    }

    /// Reveal-time / post-action browser-tab scan over the currently displayed
    /// rows. `force` is set for event-driven syncs (a title change).
    private func scheduleBrowserTabExpansion(force: Bool = false) {
        // Mirror expandBrowserTabs' applications-only guard: with it on, the
        // expansion no-ops, so spawning the osascript scan is pure waste.
        guard effective.expandBrowserTabsAsWindows,
              !applicationsCollapseActive, phase == .visible else { return }
        scanBrowserTabs(rows: collapsedBrowserSource(), force: force) { [weak self] in
            self?.reExpandBrowserTabs()
        }
    }

    /// Pre-warm the browser-tab cache during the primed phase (while ⌘ is held,
    /// before the panel paints) from the catalog cache's windows, so the first
    /// reveal expands straight to tabs instead of showing windows that flicker
    /// into tabs ~1-2 s later. Throttled by the per-window TTL, so rapid ⌘Tab
    /// cycling doesn't re-spawn osascript. The completion re-expands only if the
    /// panel is already visible by the time it lands (otherwise `reveal()` picks
    /// up the now-warm cache itself).
    private func prewarmBrowserTabs() {
        guard effective.expandBrowserTabsAsWindows,
              !applicationsCollapseActive else { return }
        var source = browserTabMRUActive ? collapsedBrowserSource()
            : cache.rows(orderedBy: mru.order, filter: activeFilterConfig)
        if !browserTabMRUActive, windowsOnlyMode, let pid = windowsOnlyPid {
            source.removeAll { $0.pid != pid }
        }
        scanBrowserTabs(rows: source, force: false) { [weak self] in
            self?.reExpandBrowserTabs()
        }
    }

    /// Re-derive the expanded `baseRows` from `collapsedBrowserSource()` after a scan
    /// landed (or after an optimistic cache edit) and re-render. By default skips
    /// the re-render only when nothing visible changed — a tab added/closed
    /// (count) OR any tab's title updated (e.g. "New Tab" → the loaded page title);
    /// `force` re-renders regardless (used after closing a tab).
    private func reExpandBrowserTabs(force: Bool = false) {
        guard phase == .visible else { return }
        let expanded = applyBrowserTabMRU(expandBrowserTabs(collapsedBrowserSource()))
        guard force || Self.rowsDifferVisibly(expanded, baseRows) else { return }
        baseRows = expanded
        refreshDisplay()
    }

    /// Whether two row sequences differ in a way the user would see — a different
    /// count, or any row whose displayed title changed. Used so a browser-tab
    /// re-scan that loaded new titles (same tab count) still re-renders.
    static func rowsDifferVisibly(_ a: [SwitcherRow], _ b: [SwitcherRow]) -> Bool {
        guard a.count == b.count else { return true }
        for (x, y) in zip(a, b) where x.identity != y.identity || x.windowTitle != y.windowTitle
            || x.browserTab?.url != y.browserTab?.url
            || x.browserTab?.isActive != y.browserTab?.isActive { return true }
        return false
    }

    /// Select the window-switch target for a fast Cmd+` chord that commits
    /// while still in the primed phase (release of Cmd before the panel
    /// reveals). Mirrors the linear advance the visible phase would have
    /// produced: sort the front app's windows by MRU, then pick `delta`
    /// positions away from the current front window with wrap.
    private func pickWindowsOnlyTarget(pid: pid_t, delta: Int) -> SwitcherRow? {
        // Warm cache ONLY — this runs inside commit() on the main actor, so it
        // must never trigger a synchronous cross-process AppCatalog.snapshot().
        // On a cold cache (the brief boot/AX-regrant window) it returns nil and
        // the caller falls back to a cheap, main-safe app activation.
        var candidates = cache.rows(orderedBy: mru.order, filter: activeFilterConfig).filter { $0.pid == pid && $0.window != nil }
        guard !candidates.isEmpty else { return nil }
        candidates = windowMRU.sortRows(candidates, forPid: pid)
        let count = candidates.count
        let target = ((delta % count) + count) % count
        return candidates[target]
    }

    /// The row a quick ⌘⇥ tap would activate: the eligible app's most recently
    /// used catalogued window, or its scoped windowless row under a narrowed
    /// scope. `rows` is the `applyPerAppWindowMRU`-sorted scoped list built by
    /// commit(), so the first windowed row for a pid is the app's window-MRU
    /// front (#83); under `.mru` with tab recency a browser gets its most recently
    /// used tab row.
    ///
    /// While the panel collapses to one row per app, that leading row is not
    /// necessarily the one the panel would show: with `sinkMinimizedWindows` on,
    /// `collapseToApplications` elects the app's first *visible* window, and a
    /// just-minimized window can still lead the run on recency alone — a same-pid
    /// run can straddle the bucket boundary, and under `.alphabetical` /
    /// `.launchOrder` an app's rows are contiguous across status buckets outright.
    /// Committing it would un-minimize a window the user deliberately put away
    /// (`Activator` un-minimizes whatever it is handed), so mirror the panel's
    /// election here — `quickTapMatchesPanelElection` pins that both paths apply
    /// the same election rule to the same rows. The two row sets are not
    /// identical, though: the panel reveal scope-filters before collapsing while
    /// this path does not, so a scoped shortcut can still land on a different
    /// window. Both halves of the sinking gate matter:
    /// expanded (per-window) lists keep the plain first-row behavior, where each
    /// window is its own row and the leading one is genuinely what the panel
    /// selects, and with sinking off recency wins outright (#159).
    ///
    /// nil — a windowless app under All Spaces, a cold cache, or a narrowed
    /// scope with no eligible app — makes commit() fall back or no-op.
    private func primedAppTargetRow(in rows: [SwitcherRow], scope: SpaceScope) -> SwitcherRow? {
        guard let app = eligiblePrimedApp(in: rows, scope: scope) else { return nil }
        let pid = app.pid
        // Choose the application before expanding its tabs: a quick app switch
        // must still step between applications, never between the current app's
        // tabs.
        let candidates: [SwitcherRow]
        if browserTabMRUActive, effective.sortOrder == .mru,
           !collapsesApp(bundleID: app.bundleIdentifier),
           BrowserTabs.Family.from(bundleID: app.bundleIdentifier) != nil {
            candidates = applyBrowserTabMRU(expandBrowserTabs(rows.filter { $0.pid == pid }))
        } else {
            candidates = rows
        }
        let requiresWindow = scope == .allSpaces
        return Self.primedTargetIndex(
            count: candidates.count,
            preferVisible: collapsesApp(bundleID: app.bundleIdentifier) && sinksMinimizedWindows,
            eligible: { candidates[$0].pid == pid && (!requiresWindow || candidates[$0].window != nil) },
            isMinimized: { candidates[$0].isMinimized }
        ).map { candidates[$0] }
    }

    /// Pure index-level core of `primedAppTargetRow` (split out for unit tests,
    /// like `PrimedSelection.eligibleIndex`). Returns the first eligible index, upgraded to
    /// the first eligible non-minimized one when `preferVisible` is set and any
    /// exists. Single pass, no allocation — this is the hottest commit path.
    nonisolated static func primedTargetIndex(
        count: Int,
        preferVisible: Bool,
        eligible: (Int) -> Bool,
        isMinimized: (Int) -> Bool
    ) -> Int? {
        var first: Int?
        for index in 0..<count where eligible(index) {
            if !preferVisible || !isMinimized(index) { return index }
            if first == nil { first = index }        // all-minimized fallback
        }
        return first
    }

    /// App priming is Space-agnostic; remap it to scoped rows at commit time.
    private func eligiblePrimedApp(in rows: [SwitcherRow], scope: SpaceScope) -> NSRunningApplication? {
        guard scope != .allSpaces else {
            guard primedApps.indices.contains(primedIndex) else { return nil }
            return primedApps[primedIndex]
        }
        return PrimedSelection.eligibleIndex(
            primedPids: primedApps.map(\.pid),
            eligiblePids: Set(rows.compactMap(\.pid)),
            step: primedStepDelta,
            direction: primedFirstDirection,
            anchorPid: mru.order.first,
            startsInMiddle: PrimedSelection.startsInMiddle(
                sort: effective.sortOrder, selection: Preferences.shared.initialSelection),
            excludedAt: primedExcludedIndex
        ).map { primedApps[$0] }
    }

    /// The window row a `.mruWindows` fast tap-release should activate: the
    /// globally window-MRU-sorted rows stepped by `primedStepDelta` from the
    /// current window (`primedRecencyIndex`), mirroring the default selection
    /// `reveal()` lands on
    /// when the panel actually shows. nil if no windowed rows are catalogued yet.
    private func primedWindowMRUTargetRow() -> SwitcherRow? {
        // Signposted so the fast tap-release sort cost can be read in Instruments
        // (Points of Interest, category "reveal"); near-zero when not recording.
        // Reuses `applyWindowMRUSort` + `applyApplicationsOnly` deliberately so the
        // row a fast tap activates is byte-identical to the one a held-open panel
        // would select (the held panel collapses after the sort — see `reveal()`).
        let sorted = Log.reveal.withIntervalSignpost("primed.windowMRU") {
            applyApplicationsOnly(applyWindowMRUSort(cache.rows(orderedBy: mru.order, filter: activeFilterConfig)))
        }
        guard !sorted.isEmpty else { return nil }
        return sorted[primedRecencyIndex(in: sorted)]
    }

    /// The row a browser-tab-MRU fast tap-release should activate: the fully
    /// expanded, tab-recency-sorted rows stepped by `primedStepDelta` from the
    /// current tab (`primedRecencyIndex`), mirroring the selection `reveal()` lands on. May
    /// be a browser-tab row, so the caller routes it through `activation(for:)`.
    private func primedBrowserTabMRUTargetRow() -> SwitcherRow? {
        let sorted = Log.reveal.withIntervalSignpost("primed.tabMRU") {
            applyBrowserTabMRU(expandBrowserTabs(collapsedBrowserSource()))
        }
        guard !sorted.isEmpty else { return nil }
        return sorted[primedRecencyIndex(in: sorted)]
    }

    /// Row `primedStepDelta` reaches in recency-sorted rows; see `PrimedSelection.recencyRowIndex`.
    private func primedRecencyIndex(in rows: [SwitcherRow]) -> Int {
        PrimedSelection.recencyRowIndex(
            rowPids: rows.map(\.pid), front: mru.order.first,
            appsAhead: primedExcludedIndex.map { primedApps.prefix($0).map(\.pid) }, step: primedStepDelta)
    }

    private func bumpWindowMRUIfPossible(for row: SwitcherRow) {
        guard let win = row.window, let pid = row.pid else { return }
        let wid = Activator.resolvedWindowID(cached: row.cgWindowID) { PrivateAPI.cgWindowId(of: win) }
        guard wid != 0 else { return }
        windowMRU.bump(pid: pid, wid: wid)
    }

    /// Bump the unified tab+window MRU for a committed row (#39). No-op unless the
    /// tab MRU is *enabled* — the feed gate, not the narrower `browserTabMRUActive`,
    /// so the order stays warm even while another sort is selected. A tab row keys
    /// by (parent wid, tab title); any other windowed row by its CGWindowID.
    private func bumpTabMRUIfPossible(for row: SwitcherRow) {
        guard browserTabMRUEnabled, let key = BrowserTabMRUTracker.key(for: row) else { return }
        tabMRU.bump(key)
    }

    /// Build the activation closure for a committed `row`, bumping every MRU
    /// tracker so the next ⌘Tab returns here. A browser-tab row raises its window when
    /// the tab is already showing, else selects it via Apple Events (it's not a real
    /// window), and bumps only the app + tab MRU — all
    /// of a window's tab rows share one CGWindowID, so the window MRU would be the
    /// wrong granularity. A Handoff row presses the Dock item, re-activating the
    /// previous app if the press fails; any other row raises its window. Shared by
    /// the visible and primed commit paths. With `selectTab` false a tab row only
    /// raises its window over AX and leaves the tab MRU to the title observer.
    private func activation(
        for row: SwitcherRow,
        selectTab: Bool,
        instantSpace: Bool,
        completion: @escaping @MainActor @Sendable () -> Void
    ) -> (() -> Void)? {
        if let pid = row.pid { mru.bump(pid) }
        if let bt = row.browserTab, let app = row.app, let window = row.window {
            guard selectTab else {
                return { Activator.activate(row, instantSpace: instantSpace, completion: completion) }
            }
            bumpTabMRUIfPossible(for: row)
            let tabIndex = bt.index
            let parentTitle = bt.parentTitle
            let tabs = browserTabsCache[AXRef(element: window)]?.tabs ?? []
            let selectOverAppleEvents = {
                BrowserTabs.commitTab(at: tabIndex, in: app, window: window, title: parentTitle)
                completion()
            }
            guard !tabs.isEmpty else { return selectOverAppleEvents }
            let commitGeneration = revealGeneration
            return { [weak self] in
                // `bt.isActive` is as stale as the last tab scan, so read the window's live title.
                DispatchQueue.global(qos: .userInitiated).async {
                    let liveTitle = Activator.scanTitle(of: window, timeout: 0.25)
                    DispatchQueue.main.async {
                        // A switcher opened during the read owns the focus now.
                        guard self?.revealGeneration == commitGeneration else { return completion() }
                        if Self.raisesWindowToShowTab(at: tabIndex, tabs: tabs, liveWindowTitle: liveTitle) {
                            Activator.activate(row, instantSpace: instantSpace, completion: completion)
                        } else {
                            selectOverAppleEvents()
                        }
                    }
                }
            }
        }
        if let suggestion = row.handoff {
            // A failed press leaves us frontmost (the reveal activated us), so hand focus back.
            let previous = previousFrontmostApp
            let commitGeneration = revealGeneration
            return { [weak self] in
                let result = Activator.openHandoff(suggestion)
                if !Activator.handoffPressOpened(result), let previous, !previous.isTerminated {
                    Activator.activateProcess(previous)
                }
                if result == .cannotComplete {
                    // A timed-out press the Dock never acted on leaves us frontmost with no window.
                    // A switcher opened since then owns the focus.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard self?.revealGeneration == commitGeneration else { return }
                        if NSApp.isActive, let previous, !previous.isTerminated { Activator.activateProcess(previous) }
                    }
                }
                completion()
            }
        }
        bumpWindowMRUIfPossible(for: row)
        bumpTabMRUIfPossible(for: row)
        return { Activator.activate(row, instantSpace: instantSpace, completion: completion) }
    }

    private func commit() {
        // No open session: a quick tap's release reaches here twice, once from
        // reveal()'s post-present rescue and once from the tap's queued
        // `.releaseCmd`. The second one must not bump `revealGeneration` (that
        // cancels the first commit's `finishDismiss`) or order the panel out
        // while the first commit's focus writes are still in flight.
        guard phase != .idle else { return }
        // Drilled-in commits go through the tab activation path instead of
        // activating the parent window.
        if tabDrillActive {
            commitTab()
            return
        }
        let commitStart = ContinuousClock.now
        let commitInterval = Log.reveal.beginInterval("commit")
        revealTimer?.invalidate()
        revealTimer = nil
        tabPrefetchTimer?.invalidate()
        tabPrefetchTimer = nil
        let currentPhase = phase
        let instantSpace = Preferences.shared.instantSpaceSwitch
        revealGeneration &+= 1
        let commitGeneration = revealGeneration
        let finishDismiss: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.revealGeneration == commitGeneration, self.phase == .idle else { return }
            self.dismissPanels()
        }
        var pendingActivation: (() -> Void)?

        switch currentPhase {
        case .visible:
            if rows.indices.contains(index) {
                // `activation(for:)` handles the browser-tab vs. window split and
                // bumps the app / window / tab MRU trackers.
                pendingActivation = activation(for: rows[index], selectTab: true, instantSpace: instantSpace, completion: finishDismiss)
            }
        case .primed:
            if windowsOnlyMode, let pid = windowsOnlyPid {
                if let row = pickWindowsOnlyTarget(pid: pid, delta: windowsOnlyPrimedDelta) {
                    if let p = row.pid { mru.bump(p) }
                    bumpWindowMRUIfPossible(for: row)
                    pendingActivation = { Activator.activate(row, instantSpace: instantSpace, completion: finishDismiss) }
                } else if let app = NSRunningApplication(processIdentifier: pid) {
                    // Cold cache (brief boot/AX-regrant window): no windowed rows
                    // cached yet. Activate the app — cheap and main-safe — rather
                    // than blocking the commit on a synchronous AX scan.
                    mru.bump(pid)
                    pendingActivation = { Activator.activateApp(app, completion: finishDismiss) }
                }
            } else if browserTabMRUActive, effective.sortOrder == .mruWindows,
                      let row = primedBrowserTabMRUTargetRow() {
                // Tab-level fast tap-release: activate the tab/window the visible
                // switcher would have selected, stepped by unified tab recency, so a
                // quick ⌘⇥ returns to the previous *tab* exactly like the panel.
                pendingActivation = activation(for: row, selectTab: true, instantSpace: instantSpace, completion: finishDismiss)
            } else if effective.sortOrder == .mruWindows,
                      let row = primedWindowMRUTargetRow() {
                // Window-level fast tap-release: activate the window the visible
                // switcher would have selected (stepped by recency, not by app),
                // so a quick ⌘⇥ toggles windows exactly like the panel would.
                if let p = row.pid { mru.bump(p) }
                bumpWindowMRUIfPossible(for: row)
                pendingActivation = { Activator.activate(row, instantSpace: instantSpace, completion: finishDismiss) }
            } else {
                let scope = (activeFilterConfig ?? CatalogFilter.config()).spaceScope
                // Warm cache ONLY — commit() is the hottest path, so this must
                // never trigger a synchronous cross-process AppCatalog.snapshot().
                // Under All Spaces the target app is primed directly, so skip
                // the rows build when nothing is primed (#112 no-op tap).
                let rows = scope == .allSpaces && !primedApps.indices.contains(primedIndex)
                    ? []
                    : applyPerAppWindowMRU(cache.rows(orderedBy: mru.order, filter: activeFilterConfig))
                if let row = primedAppTargetRow(in: rows, scope: scope) {
                    // Under a narrowed Space scope the app-level MRU step is
                    // remapped onto apps still represented by scoped rows, so a
                    // tap can't fall back to an app on another Space.
                    // A browser tab switches only with tab drill-in on; otherwise its window is raised.
                    pendingActivation = activation(for: row, selectTab: Preferences.shared.tabDrillEnabled,
                                                   instantSpace: instantSpace, completion: finishDismiss)
                } else if scope == .allSpaces || !cache.hasCompletedFullScan,
                          primedApps.indices.contains(primedIndex) {
                    // Raw-MRU fallback: a windowless app under All Spaces, or a
                    // cold cache (no full scan yet at boot/AX-regrant — "cache
                    // empty" means "unknown", not "nothing on this Space", and
                    // a dead ⌘⇥ is worse than a possible Space jump in those
                    // first seconds). A narrowed scope with a scanned cache and
                    // no eligible app stays a no-op.
                    let app = primedApps[primedIndex]
                    mru.bump(app.pid)
                    pendingActivation = { Activator.activateApp(app, completion: finishDismiss) }
                }
            }
        case .idle:
            break
        }

        phase = .idle
        cache.setPanelVisible(false)
        dockBadgeObserver.stop()
        // Keep the panel ordered until external AX focus writes finish; ordering
        // it out first lets WindowServer route focus back to the wrong window.
        // `vanish()` hides it visually now (or fades it out, #208) so a busy target's AX
        // timeouts never show as a lingering panel; `finishDismiss` does the real orderOut.
        if let pendingActivation {
            CommitFeedback.play()
            vanishPanels()
            endCommitInterval(commitInterval, startedAt: commitStart)
            pendingActivation()
        } else {
            finishDismiss()
            endCommitInterval(commitInterval, startedAt: commitStart)
        }
        primedApps = []
        rows = []
        baseRows = []
        windowsOnlyMode = false
        windowsOnlyPid = nil
        windowsOnlyPrimedDelta = 0
        closedTombstones.removeAll()
        quittingPids.removeAll()
        // Drop any focused-window prefetch so it can't survive into the next
        // session and be adopted by a gesture/scoped open that skips the primed
        // prefetch (those call reveal() directly).
        clearFocusedWindowCapture()
        prefetchedTarget = nil
        visibleSince = nil
        // We picked a target — `pendingActivation` activates it, so there's
        // nothing to restore. Without a pick (committing out of the empty
        // state, or a primed commit that resolved no app) undo present()'s
        // self-activation like cancel() does, then drop the captured app.
        if pendingActivation == nil {
            restorePreviousFrontmostApp()
        }
        previousFrontmostApp = nil
        resetLetterBuffer()
        resetSearch()
    }

    /// Closes the `commit` signpost once the panel is hidden. Over 100 ms means a
    /// synchronous call blocked main between the commit (⌘ release, Return, click) and the hide (#146, #272).
    private func endCommitInterval(_ interval: OSSignpostIntervalState, startedAt start: ContinuousClock.Instant) {
        Log.reveal.endInterval("commit", interval)
        let elapsedMs = Int((ContinuousClock.now - start) / .milliseconds(1))
        if elapsedMs > 100 {
            Log.switcher.error("Commit took \(elapsedMs) ms to hide the panel")
        }
    }

    private func cancel() {
        revealTimer?.invalidate()
        revealTimer = nil
        revealGeneration &+= 1
        phase = .idle
        cache.setPanelVisible(false)
        dockBadgeObserver.stop()
        dismissPanels()
        primedApps = []
        rows = []
        baseRows = []
        windowsOnlyMode = false
        windowsOnlyPid = nil
        windowsOnlyPrimedDelta = 0
        closedTombstones.removeAll()
        quittingPids.removeAll()
        tabDrillActive = false
        tabDrillHint = nil
        tabTitles = []
        tabStripItems = []
        liveTabElements = []
        drillWindowRows = []
        tabIndex = 0
        drillWindow = nil
        hotkey.setTabDrillActive(false)
        tabPrefetchCache.removeAll()
        tabPrefetchInFlight.removeAll()
        tabPrefetchTimer?.invalidate()
        tabPrefetchTimer = nil
        resetLetterBuffer()
        resetSearch()
        clearFocusedWindowCapture()
        openTargetScreen = nil
        prefetchedTarget = nil
        visibleSince = nil
        // Dismissing without picking: undo the self-activation `present()` did for
        // the glass backdrop and put the user back in the app they came from.
        restorePreviousFrontmostApp()
    }

    /// Re-activate whatever app was frontmost when the switcher opened (captured
    /// in `reveal()`), undoing `present()`'s self-activation. No-op if there was
    /// none or it has since quit.
    private func restorePreviousFrontmostApp() {
        guard let app = previousFrontmostApp, !app.isTerminated else {
            previousFrontmostApp = nil
            return
        }
        previousFrontmostApp = nil
        Activator.activateProcess(app)
    }

    /// The window drill's highlighted window, else the highlighted row.
    private var visibleActionTarget: SwitcherRow? {
        guard phase == .visible, rows.indices.contains(index) else { return nil }
        let row: SwitcherRow
        if windowDrillActive {
            guard drillWindowRows.indices.contains(tabIndex) else { return nil }
            row = drillWindowRows[tabIndex]
        } else {
            // A tab drill lists tabs, not windows, so window actions stay off there.
            guard !tabDrillActive else { return nil }
            row = rows[index]
        }
        // System permission/consent windows can't be acted on from the switcher
        // (close/quit/minimize/hide) — the user must enter them and click
        // Deny / Open Settings themselves.
        guard !row.isSystemDialog else { return nil }
        return row
    }

    /// Full-screen minimization is a multi-stage AX operation. Refresh only
    /// after Activator reports that the final mutation ran; scheduling the usual
    /// 250 ms refresh when the key is pressed would race the Space transition
    /// and leave `isMinimized` stale in the still-visible switcher.
    private func performMinimizeAction() {
        guard let row = visibleActionTarget else { return }
        let gen = revealGeneration
        Activator.minimizeWindow(row) { [weak self] in
            guard let self, gen == self.revealGeneration, self.phase == .visible else { return }
            self.scheduleVisibleRefresh(after: 0.25)
        }
    }

    private func performOnVisibleTarget(_ action: (SwitcherRow) -> Void) {
        guard let row = visibleActionTarget else { return }
        action(row)
        scheduleVisibleRefresh(after: 0.25)
    }

    /// Window-management chords act on the window that was current when the
    /// switcher opened (`openFocusedWindow`), not the highlighted row. A live
    /// `frontmostApplication` read can't be used here: once our key panel is on
    /// screen the system reports BetterCmdTab as frontmost, so the chord would
    /// no-op. The switcher stays open so chords can be chained.
    private func arrangeFrontmost(_ arrangement: WindowArrangement) {
        if phase == .visible {
            guard let window = openFocusedWindow else { return }
            Activator.arrange(window: window, arrangement)
            scheduleVisibleRefresh(after: 0.25)
        } else {
            // Switcher closed: the global tap chord delivered this. Act on the
            // live frontmost window — no panel is up, so it's the user's app.
            if !SpacePanel.routeArrangement(arrangement) { Activator.arrangeFrontmostWindow(arrangement) }
        }
    }

    /// Move the current window to the adjacent display in `direction`. While the
    /// switcher is open this targets the window captured at open and the panel
    /// stays open so the move can be repeated; closed, it moves the live
    /// frontmost window.
    private func performMove(_ direction: MoveDirection) {
        if phase == .visible {
            guard let window = openFocusedWindow else { return }
            Activator.moveToDisplay(window: window, direction: direction)
            scheduleVisibleRefresh(after: 0.2)
        } else {
            Activator.moveFrontmostWindowToDisplay(direction: direction)
        }
    }

    /// Restore the current window to the frame captured before its last arrange /
    /// move (⌃⌘⌫ by default). Open: acts on the window captured at open and keeps
    /// the panel up so it can be repeated; closed: the live frontmost window.
    private func performRestoreFrame() {
        if phase == .visible {
            guard let window = openFocusedWindow else { return }
            Activator.restoreFrame(window: window)
            scheduleVisibleRefresh(after: 0.25)
        } else {
            Activator.restoreFrontmostWindowFrame()
        }
    }

    private func performQuitAction() {
        quitVisibleTarget(force: false)
    }

    /// Quit (or force-quit) the highlighted app and drop it from the switcher
    /// immediately. Unlike closing a single window, quitting removes the whole
    /// app, so we must NOT demote it to a windowless row — that's the brief
    /// "no windows" flash the user sees while the app's windows close before the
    /// process actually terminates. `quittingPids` suppresses re-adds from the
    /// refresh until `handleAppTerminated` fires; a safety timeout un-suppresses
    /// the app if the quit was vetoed (e.g. an unsaved-changes dialog).
    private func quitVisibleTarget(force: Bool) {
        guard let row = visibleActionTarget, let pid = row.pid,
              Activator.quitApp(row, force: force) else { return }
        exitTabDrill()
        // Record an app-level entry (no document) so a quit app can be relaunched
        // from recently-closed search. Regular apps only — system dialog hosts
        // shouldn't be reopenable.
        if row.app?.activationPolicy == .regular, let bundleID = row.bundleIdentifier {
            RecentlyClosedStore.shared.record(
                bundleID: bundleID,
                appName: row.appName,
                title: "",
                documentPath: nil
            )
        }

        quittingPids.insert(pid)
        baseRows.removeAll { $0.pid == pid }
        if baseRows.isEmpty {
            cancel()
            return
        }
        refreshDisplay()
        scheduleVisibleRefresh(after: 0.25)

        // Safety net: if the app is still alive after the grace (quit vetoed by a
        // save dialog, a modal, etc.), stop suppressing it so it reappears.
        let gen = revealGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + quitSuppressTTL) { [weak self] in
            guard let self, gen == self.revealGeneration else { return }
            guard self.quittingPids.remove(pid) != nil, self.phase == .visible else { return }
            self.scheduleVisibleRefresh()
        }
    }

    // MARK: - Window drill and shelf

    /// Window drill (#80): the app's windows in the strip, or in the shelf (#211)
    /// when it is on. Warm cache only, no AX walk. False when ineligible.
    @discardableResult
    private func enterWindowDrillIfEligible() -> Bool {
        guard Preferences.shared.windowDrillEnabled || effective.windowShelf != .off, phase == .visible else { return false }
        cancelShelfHoverGrace()
        let candidates = windowsOfSelectedApp()
        // A one-window drill would pick what picking the app already does.
        guard candidates.count >= 2, let anchor = rows[index].window else { return false }
        showWindowDrill(candidates, anchor: anchor)
        return true
    }

    private func showWindowDrill(_ windows: [SwitcherRow], anchor: AXUIElement, selectedIndex: Int = 0) {
        drillWindowRows = windows
        applyDrill(
            titles: windows.map { DrillRouting.stripTitle(windowTitle: $0.windowTitle, appName: $0.appName) },
            liveTabs: windows.compactMap(\.window),
            backend: .appWindows,
            window: anchor,
            selectedIndex: selectedIndex
        )
    }

    /// Closes the drill's highlighted window and keeps the drill on the rest.
    private func closeDrilledWindow() {
        guard let row = visibleActionTarget, let closed = row.window else { return }
        recordClosedTombstone(for: row)
        Activator.closeWindow(row)
        if row.isFullscreen {
            cancel()
            return
        }
        windowsByPidMemo = nil
        let remaining = drillWindowRows.filter { $0.window.map { !CFEqual($0, closed) } ?? true }
        // commitTab requires the app row to still show `drillWindow`, so closing that one ends the drill.
        if let anchor = drillWindow, !CFEqual(anchor, closed), remaining.count >= 2 {
            showWindowDrill(remaining, anchor: anchor, selectedIndex: min(tabIndex, remaining.count - 1))
        } else {
            exitTabDrill()
        }
        scheduleVisibleRefresh(after: 0.25)
    }

    /// The highlighted app's windows: warm cache, the panel's filter, window-MRU order.
    private func windowsOfSelectedApp() -> [SwitcherRow] {
        guard rows.indices.contains(index) else { return [] }
        let row = rows[index]
        guard collapsesApp(bundleID: row.bundleIdentifier) else { return [] }
        // An inline browser-tab row is already a leaf (mirrors enterTabDrill),
        // and a windowless app has nothing to list.
        guard row.browserTab == nil, row.window != nil, let pid = row.pid else { return [] }
        let byPid = windowsByPidMemo ?? readWindowsByPid()
        windowsByPidMemo = byPid
        // Sorted per lookup: window-MRU bumps land while the panel is open.
        return windowMRU.sortRows(byPid[pid] ?? [], forPid: pid)
    }

    private func readWindowsByPid() -> [pid_t: [SwitcherRow]] {
        // Tombstones: the cache lists a just-closed window until its AX close lands.
        let windowRows = filterClosedTombstones(cache.rows(orderedBy: mru.order, filter: activeFilterConfig))
            .filter { $0.window != nil }
        var byPid: [pid_t: [SwitcherRow]] = [:]
        for row in windowRows {
            guard let pid = row.pid else { continue }
            byPid[pid, default: []].append(row)
        }
        return byPid
    }

    private var windowDrillActive: Bool { tabDrillActive && tabDrillBackend == .appWindows }

    /// A window drill the shelf (#211) shows keeps the strip shut. A shelf hidden
    /// for lack of room leaves the strip as the drill's only view.
    private var tabStripContents: [TabStripItem]? {
        if windowDrillActive && !shelf.isHidden { return nil }
        if tabDrillActive { return tabStripItems }
        return tabDrillHint.map { [TabStripItem(title: $0, faviconKey: nil)] }
    }

    private func showSelection() {
        cancelShelfHoverGrace() // a keyboard step outranks a hover still in its grace
        eachSwitcher { $0.setSelectedIndex(index) }
        if updateWindowShelf() { presentPanels() }
    }

    private func releaseIdleViews() {
        eachSwitcher { $0.releaseIdleResources() }
        eachShelf { $0.releaseIdleResources() }
        eachShelf { $0.isHidden = true }
        windowsByPidMemo = nil
        cancelShelfHoverGrace()
        lastHoverPoint = nil
    }

    /// The rows were rebuilt, so the catalog may hold new windows: re-read them.
    private func relistWindowShelf() {
        windowsByPidMemo = nil
        if windowDrillActive {
            // Same windows in the same order (the strip's titles are index-aligned), fresh state such as minimized.
            let fresh = windowsOfSelectedApp()
            drillWindowRows = drillWindowRows.map { drilled in
                guard let window = drilled.window else { return drilled }
                return fresh.first { $0.window.map { CFEqual($0, window) } ?? false } ?? drilled
            }
        }
        updateWindowShelf()
    }

    /// Shows the highlighted app's windows in the shelf (the open window drill's rows when there is one). True when its size changed.
    @discardableResult
    private func updateWindowShelf() -> Bool {
        let sizeBefore = shelf.isHidden ? nil : shelf.intrinsicContentSize
        func hide() -> Bool {
            eachShelf { $0.isHidden = true }
            return sizeBefore != nil
        }
        guard let layoutMode = effective.windowShelf.layoutMode else { return hide() }
        let windows = windowDrillActive ? drillWindowRows : windowsOfSelectedApp()
        let minimumWindows = Preferences.shared.windowShelfSingleWindow ? 1 : 2
        guard windows.count >= minimumWindows else { return hide() }
        // Every tile is the same app, so tiles carry window titles and nothing else.
        var shelfEffective = effective
        shelfEffective.showApplicationNames = false
        shelfEffective.showWindowTitleLabel = true
        shelfEffective.letterHintsEnabled = false
        shelfEffective.showUnreadBadges = false
        let metrics = SwitcherMetrics.forScale(
            SwitcherMetrics.scale(forPercent: effective.panelScalePercent),
            layoutMode: layoutMode,
            fontScale: effective.fontScale.multiplier,
            letterHints: shelfEffective.letterHintsEnabled,
            showAppNames: shelfEffective.showApplicationNames,
            showWindowTitles: shelfEffective.showWindowTitleLabel
        )
        eachShelf {
            $0.configure(rows: windows, labels: [], selectedIndex: windowDrillActive ? tabIndex : -1,
                            metrics: metrics, effective: shelfEffective)
        }
        eachShelf { $0.isHidden = false }
        // Past the room, the panel would slide or clamp and the switcher row would move.
        let visible = panel.sharedLayoutFrame ?? panel.activeScreen().visibleFrame
        let prefs = Preferences.shared
        let room = SwitcherPanel.room(in: visible, position: prefs.verticalPosition,
                                      topOffsetPercent: prefs.topOffsetPercent, hanging: stack.shelfExtent)
        guard stack.fittingSize.height <= room else { return hide() }
        stack.needsLayout = true
        return shelf.intrinsicContentSize != sizeBefore
    }

    fileprivate func hoverShelfWindow(at shelfIndex: Int) {
        cancelShelfHoverGrace()
        lastVisibleActivity = Date() // #16: mouse steering keeps the panel alive
        guard selectShelfWindow(at: shelfIndex) else { return }
        eachShelf { $0.setSelectedIndex(tabIndex) }
    }

    /// `commit()` picks the drilled window; a one-window shelf has no drill, and its window is the app's.
    fileprivate func commitShelfWindow(at shelfIndex: Int) {
        guard phase == .visible else { return }
        _ = selectShelfWindow(at: shelfIndex)
        commit()
    }

    private func selectShelfWindow(at shelfIndex: Int) -> Bool {
        guard phase == .visible, windowDrillActive || enterWindowDrillIfEligible(),
              drillWindowRows.indices.contains(shelfIndex) else { return false }
        tabIndex = shelfIndex
        return true
    }

    // MARK: - Browser tab drill-in

    /// Drill into the highlighted row's tab group. Two backends:
    /// - **AppleScript** for known browser families (Safari, Chrome, Arc,
    ///   Brave, Edge, Vivaldi, Opera, Dia). AX scraping is unreliable across
    ///   browser versions — the scripting dictionaries are stable.
    /// - **Accessibility** as a fallback for AppKit-native tabbed apps
    ///   (Finder, Terminal, iTerm) by recursive AX walk for the first tab
    ///   group.
    /// Both run off-main; the strip appears once titles land. Silently
    /// no-ops if no tabs are found.
    private func enterTabDrill() {
        guard Preferences.shared.tabDrillEnabled else { return }
        guard phase == .visible, rows.indices.contains(index) else { return }
        let row = rows[index]
        // Already an inline browser-tab row — it *is* a tab, so there's nothing
        // further to drill (its window is the parent browser window).
        guard row.browserTab == nil else { return }
        guard let window = row.window, let app = row.app else { return }
        // Native macOS window tabs: the sibling tab windows + titles were already
        // resolved during the scan, so the strip appears instantly with no fetch.
        // Committing a strip entry raises that tab's window (selecting the tab).
        if row.tabWindows.count > 1 {
            // The strip is ordered by the app's tab bar, so the tab being drilled
            // is wherever the user sees it — not index 0.
            applyDrill(
                titles: row.tabWindows.map(\.title),
                liveTabs: row.tabWindows.map(\.ref),
                backend: .windows,
                window: window,
                selectedIndex: row.tabWindows.firstIndex { CFEqual($0.ref, window) } ?? 0
            )
            return
        }
        // Never drill our own windows — the AX walk would run in-process off the
        // main thread and crash the layout engine (see `isOwnProcess`).
        guard !Self.isOwnProcess(app) else { return }
        // Cache hit: drill-in is instant — strip appears on the same run
        // loop tick.
        if let cached = tabPrefetchCache[AXRef(element: window)], !cached.titles.isEmpty {
            applyDrill(titles: cached.titles, faviconKeys: cached.faviconKeys, liveTabs: cached.liveTabs, backend: cached.backend, window: window)
            return
        }
        let isBrowser = (BrowserTabs.Family.from(bundleID: app.bundleIdentifier) != nil)
        // Reuse tab AXUIElements already discovered by the cache snapshot when
        // available — saves a recursive AX walk on every non-browser drill-in
        // (Finder/Terminal/etc.). Browsers ignore this and run AppleScript.
        let prefetchedTabs = isBrowser ? [] : row.tabs
        let title = row.windowTitle
        let gen = revealGeneration
        let inFlightKey = AXRef(element: window)
        guard !tabDrillFetchInFlight.contains(inFlightKey) else { return }
        tabDrillFetchInFlight.insert(inFlightKey)
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let result = Self.fetchTabsBlocking(app: app, window: window, title: title, isBrowser: isBrowser, prefetchedTabs: prefetchedTabs)
            DispatchQueue.main.async {
                guard let self else { return }
                self.tabDrillFetchInFlight.remove(inFlightKey)
                guard gen == self.revealGeneration, self.phase == .visible else { return }
                // A window drill (#80) opened while this fetch was in flight owns
                // the strip — a late tab result must not overwrite it (the strip
                // would show tabs while `drillWindowRows` stays populated).
                guard !self.windowDrillActive else { return }
                guard self.rows.indices.contains(self.index),
                      let currentWindow = self.rows[self.index].window,
                      CFEqual(currentWindow, window) else { return }
                switch result {
                case .tabs(let titles, let faviconKeys, let liveTabs, let backend):
                    self.applyDrill(titles: titles, faviconKeys: faviconKeys, liveTabs: liveTabs, backend: backend, window: window)
                case .failed:
                    self.showTabDrillHint(forApp: app)
                case .none:
                    break
                }
            }
        }
    }

    /// Briefly show a non-interactive hint in the tab-strip region when a browser
    /// tab drill couldn't read the browser's tabs (almost always a missing
    /// Automation permission). Does not enter drill mode, so navigation/commit
    /// are unaffected; auto-dismisses.
    private func showTabDrillHint(forApp app: NSRunningApplication) {
        guard phase == .visible, !tabDrillActive else { return }
        let name = app.localizedName ?? String(localized: "this browser")
        tabDrillHint = String(format: String(localized: "Grant Automation access to %@ in System Settings ▸ Privacy"), name)
        refreshDisplay()
        let gen = revealGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, gen == self.revealGeneration, self.tabDrillHint != nil else { return }
            self.tabDrillHint = nil
            if self.phase == .visible { self.refreshDisplay() }
        }
    }

    /// Apply a fetched/cached tab set to the panel — single sink used by
    /// both the cache-hit and async paths so they can't drift.
    ///
    /// `selectedIndex` is live-path only: `TabPrefetch` doesn't carry it, so a
    /// cache hit starts on the first tab. Only the native-window-tab branch
    /// passes a non-zero index, and it returns before the cache lookup.
    private func applyDrill(titles: [String], faviconKeys: [String?] = [], liveTabs: [AXUIElement], backend: TabDrillBackend, window: AXUIElement, selectedIndex: Int = 0) {
        // Snapshot the detach state on first entry only (a re-drill onto another
        // row must keep the original pre-drill value, not the forced `true`).
        if !tabDrillActive { stickyOpenBeforeDrill = stickyOpen }
        tabTitles = titles
        tabStripItems = titles.enumerated().map { index, title in
            TabStripItem(title: title, faviconKey: faviconKeys.indices.contains(index) ? faviconKeys[index] : nil)
        }
        liveTabElements = liveTabs
        tabDrillBackend = backend
        tabIndex = titles.indices.contains(selectedIndex) ? selectedIndex : 0
        tabDrillActive = true
        tabDrillHint = nil
        drillWindow = window
        stickyOpen = true
        hotkey.setTabDrillActive(true)
        refreshDisplay()
        resyncSecureInputChords()
        // `.appWindows` strips must never enter the TAB prefetch cache: a later
        // `\` tab drill on the same window would replay window rows as tabs
        // against stale `drillWindowRows` (#80).
        if backend != .appWindows {
            tabPrefetchCache[AXRef(element: window)] = TabPrefetch(titles: titles, faviconKeys: faviconKeys, liveTabs: liveTabs, backend: backend)
        }
    }

    /// Blocking tab fetch suitable for a background queue. Returns nil for a
    /// row that has no tab group worth a strip (so the caller can silently
    /// skip without forcing the panel into drill mode on an empty result).
    /// `prefetchedTabs` lets the caller short-circuit the recursive AX walk
    /// when the cache already discovered the tab group during its snapshot.
    /// Outcome of an off-main tab fetch. `failed` is browser-only — the
    /// AppleScript bridge errored (Automation permission/timeout) — and lets the
    /// caller surface a hint instead of silently doing nothing.
    private enum DrillFetch: @unchecked Sendable {
        case none
        case failed
        case tabs(titles: [String], faviconKeys: [String?], liveTabs: [AXUIElement], backend: TabDrillBackend)
    }

    /// AX tab enumeration must never target our own process. Accessibility
    /// requests to a *same-process* element are serviced in-process by AppKit,
    /// and reading `kAXChildrenAttribute` forces a layout pass — illegal off the
    /// main thread, which is exactly where the tab fetch runs (a background
    /// queue, so the recursive AX walk stays off the reveal path). Querying
    /// another app is safe off-main because that work happens in the *other*
    /// process and only serialized data crosses back. Our own windows (Settings,
    /// About) have no drillable tabs anyway, so skip them outright. Without this
    /// guard, having our own window highlighted (e.g. Settings open) crashes with
    /// "Modifications to the layout engine must not be performed from a
    /// background thread."
    private static func isOwnProcess(_ app: NSRunningApplication) -> Bool {
        app.pid == NSRunningApplication.current.pid
    }

    nonisolated private static func fetchTabsBlocking(app: NSRunningApplication, window: AXUIElement, title: String, isBrowser: Bool, prefetchedTabs: [AXUIElement] = []) -> DrillFetch {
        if isBrowser {
            switch BrowserTabs.tabTitles(for: app, window: window, title: title) {
            case .failed:
                return .failed
            case .tabs(let tabs):
                guard tabs.count > 1 else { return .none }
                let requests = tabs.map { BrowserFaviconCache.Request(bundleID: app.bundleIdentifier ?? "", url: $0.url) }
                BrowserFaviconCache.load(requests)
                return .tabs(
                    titles: tabs.map(\.title),
                    faviconKeys: tabs.map { BrowserFaviconCache.key(bundleID: app.bundleIdentifier, url: $0.url) },
                    liveTabs: [],
                    backend: .appleScript
                )
            case .notSupported:
                return .none
            }
        }
        let axTabs: [AXUIElement]
        if prefetchedTabs.count > 1 {
            axTabs = prefetchedTabs
        } else {
            axTabs = WindowEnumerator.tabs(in: window)
        }
        guard axTabs.count > 1 else { return .none }
        // Ordered left-to-right on screen, so the strip matches the app's own tab
        // bar rather than the tab group's internal order.
        let ordered = WindowEnumerator.orderedTabs(axTabs)
        return .tabs(titles: ordered.titles, faviconKeys: [], liveTabs: ordered.tabs, backend: .accessibility)
    }

    /// Kick a background prefetch for the highlighted row after a short
    /// settle so rapid Tab presses don't spam the AppleScript / AX scan. By
    /// the time the user reaches for `\`, the result is usually already in
    /// `tabPrefetchCache`.
    private func schedulePrefetchForCurrentSelection() {
        tabPrefetchTimer?.invalidate()
        guard Preferences.shared.tabDrillEnabled,
              phase == .visible, rows.indices.contains(index),
              let window = rows[index].window,
              let app = rows[index].app else { return }
        // Skip our own process: the prefetch AX walk runs off-main and would
        // crash the layout engine on a same-process element (see `isOwnProcess`).
        guard !Self.isOwnProcess(app) else { return }
        let key = AXRef(element: window)
        if tabPrefetchCache[key] != nil || tabPrefetchInFlight.contains(key) { return }
        let isBrowser = (BrowserTabs.Family.from(bundleID: app.bundleIdentifier) != nil)
        // Browsers reach their tabs through an AppleScript that must first
        // `AXRaise` the row's window so `window 1` resolves to it — and that
        // raise reorders the browser's windows, which the user perceives as
        // the switcher silently switching windows on mere hover. Hover must
        // never switch; only Space / Return / a click / releasing ⌘ commits.
        // So don't prefetch browsers here; the drill strip is fetched
        // on-demand when the user actually presses `\` (a deliberate gesture),
        // and the raise's side effect there is expected. The AX path used by
        // non-browser tabbed apps (Finder/Terminal/…) only reads attributes —
        // no raise — so it stays eligible for the instant-drill prefetch.
        if isBrowser { return }
        let prefetchedTabs = SendableAXElements(values: rows[index].tabs)
        let prefetchGeneration = tabPrefetchGeneration
        let timer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Phase guard: a commit can land inside the 0.18s window; its
                // baseRows reset clears the cache/in-flight sets, so without
                // this the orphaned fire would AX-walk a dismissed session.
                guard self.phase == .visible,
                      self.tabPrefetchGeneration == prefetchGeneration,
                      self.tabPrefetchCache[key] == nil,
                      !self.tabPrefetchInFlight.contains(key) else { return }
                self.tabPrefetchInFlight.insert(key)
                let gen = self.revealGeneration
                DispatchQueue.global(qos: .utility).async { [weak self] in
                    // Browsers are excluded above, so this path is AX-only and
                    // ignores `title`.
                    let result = Self.fetchTabsBlocking(
                        app: app,
                        window: window,
                        title: "",
                        isBrowser: isBrowser,
                        prefetchedTabs: prefetchedTabs.values
                    )
                    DispatchQueue.main.async {
                        guard let self, gen == self.revealGeneration,
                              prefetchGeneration == self.tabPrefetchGeneration else { return }
                        self.tabPrefetchInFlight.remove(key)
                        guard case .tabs(let titles, let faviconKeys, let liveTabs, let backend) = result, !titles.isEmpty else { return }
                        self.tabPrefetchCache[key] = TabPrefetch(titles: titles, faviconKeys: faviconKeys, liveTabs: liveTabs, backend: backend)
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tabPrefetchTimer = timer
    }

    private func exitTabDrill() {
        guard tabDrillActive else { return }
        tabDrillActive = false
        tabDrillHint = nil
        tabTitles = []
        tabStripItems = []
        liveTabElements = []
        drillWindowRows = []
        tabIndex = 0
        drillWindow = nil
        // Restore the pre-drill detach state so a `\`-toggle exit while ⌘ is held
        // re-arms commit-on-release; mouse-park / stay-open-search keep their sticky.
        stickyOpen = stickyOpenBeforeDrill
        hotkey.setTabDrillActive(false)
        refreshDisplay()
        resyncSecureInputChords()
    }

    private func advanceTab(by delta: Int) {
        guard tabDrillActive, !tabTitles.isEmpty else { return }
        let count = tabTitles.count
        tabIndex = ((tabIndex + delta) % count + count) % count
        eachSwitcher { $0.setTabStripSelectedIndex(tabIndex) }
        if windowDrillActive { eachShelf { $0.setSelectedIndex(tabIndex) } }
    }

    private func commitTab() {
        guard tabDrillActive, !tabTitles.isEmpty,
              rows.indices.contains(index),
              let app = rows[index].app,
              let window = rows[index].window,
              // The selection must still be the row the strip was built against.
              // A background refresh can drift `index` onto a different row while
              // the strip stays open (the drilled app quit, or a re-sort moved
              // rows); the captured tab elements then no longer belong to
              // rows[index]. Fall back to a plain commit rather than activating a
              // mismatched window/app.
              let dw = drillWindow, CFEqual(window, dw) else {
            exitTabDrill()
            commit()
            return
        }
        let row = rows[index]
        let chosen = tabIndex
        let backend = tabDrillBackend
        // For AX/native-window backends the target element is `liveTabElements[chosen]`
        // (an AXTab control, or a real tab window respectively). Bail to a plain
        // commit if it's somehow missing.
        let targetElement: AXUIElement? = (backend != .appleScript && liveTabElements.indices.contains(chosen))
            ? liveTabElements[chosen] : nil
        if backend != .appleScript && targetElement == nil {
            exitTabDrill()
            commit()
            return
        }
        // `.appWindows` (#80) activates `drillWindowRows[chosen]` — same bail
        // shape as the missing target element above.
        if backend == .appWindows, !drillWindowRows.indices.contains(chosen) {
            exitTabDrill()
            commit()
            return
        }
        let commitStart = ContinuousClock.now
        let commitInterval = Log.reveal.beginInterval("commit")
        let instantSpace = Preferences.shared.instantSpaceSwitch
        if let pid = row.pid { mru.bump(pid) }
        // Window MRU follows the window the user actually lands on: for the
        // window drill that's the chosen strip entry, not the collapsed row.
        bumpWindowMRUIfPossible(for: backend == .appWindows ? drillWindowRows[chosen] : row)

        revealGeneration &+= 1
        let commitGeneration = revealGeneration
        let finishDismiss: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.revealGeneration == commitGeneration, self.phase == .idle else { return }
            self.dismissPanels()
        }
        phase = .idle
        cache.setPanelVisible(false)
        dockBadgeObserver.stop()
        CommitFeedback.play()
        vanishPanels()
        endCommitInterval(commitInterval, startedAt: commitStart)
        // Activate BEFORE dismissing the panel (same reason as commit()):
        // panel.dismiss() surrenders our key window, so a synchronous activate
        // afterwards can lose focus back to the WindowServer.
        switch backend {
        case .appleScript:
            BrowserTabs.commitTab(at: chosen, in: app, window: window, title: row.windowTitle)
            finishDismiss()
        case .accessibility:
            if let tab = targetElement {
                Activator.activateTab(
                    in: app,
                    window: window,
                    tab: tab,
                    cachedWid: row.cgWindowID,
                    isMinimized: row.isMinimized,
                    instantSpace: instantSpace,
                    completion: finishDismiss
                )
            }
        case .windows:
            // The chosen tab is a real NSWindow — raising it selects that tab.
            if let tabWindow = targetElement {
                // Carry the tab window's enumeration-time WindowServer id so the
                // SLPS raise survives a stale AX element (Electron; see
                // `Activator.resolvedWindowID`).
                let cachedWid = row.tabWindows.first(where: { CFEqual($0.ref, tabWindow) })?.cgWindowID ?? 0
                let tabRow = SwitcherRow(app: app, window: tabWindow, windowTitle: row.windowTitle, isMinimized: false, cgWindowID: cachedWid)
                Activator.activate(tabRow, instantSpace: instantSpace, completion: finishDismiss)
            }
        case .appWindows:
            // The strip lists the app's own windows (#80). The chosen row was
            // captured from the warm cache with its enumeration-time
            // CGWindowID, so activating it keeps the SLPS raise fallback for
            // stale AX elements (Electron) — never rebuild it from
            // `liveTabElements`, which would drop that id.
            Activator.activate(drillWindowRows[chosen], instantSpace: instantSpace, completion: finishDismiss)
        }
        // Activating the chosen tab's app above; nothing to restore.
        previousFrontmostApp = nil
        tabDrillActive = false
        tabTitles = []
        tabStripItems = []
        liveTabElements = []
        drillWindowRows = []
        tabIndex = 0
        drillWindow = nil
        clearFocusedWindowCapture()
        hotkey.setTabDrillActive(false)
        tabPrefetchTimer?.invalidate()
        tabPrefetchTimer = nil
        primedApps = []
        rows = []
        baseRows = []
        // Match commit()/cancel(): a drill committed out of the ⌘` panel must
        // not leave the windows-only state armed, or the next plain ⌘Tab
        // re-opens (or fast-tap commits) the stale app's windows-only session.
        windowsOnlyMode = false
        windowsOnlyPid = nil
        windowsOnlyPrimedDelta = 0
        closedTombstones.removeAll()
        quittingPids.removeAll()
        resetLetterBuffer()
        resetSearch()
    }

    /// SIGKILL the highlighted app — bypasses the AppleEvent terminate() that
    /// hung apps ignore. Recorded in `RecentlyClosedStore` like a normal quit so
    /// the app can be relaunched from there.
    private func performForceQuitAction() {
        quitVisibleTarget(force: true)
    }

    private func performCloseAction() {
        if windowDrillActive {
            closeDrilledWindow()
            return
        }
        guard let row = visibleActionTarget else { return }
        // Close only applies to a real window of a running app — launchable
        // search rows have nothing to close.
        guard let closedApp = row.app, let closedPid = row.pid else { return }
        // A windowless row has nothing to close. Falling through would pointlessly
        // re-demote the app, flashing its "no window" glyph off (re-inserted
        // suppressed) and back on (the grace reveal) — a visible blink.
        guard row.window != nil else { return }

        // Inline browser-tab row: close just that tab, not its parent window.
        // `Activator.closeWindow` presses the window's AX close button / posts ⌘W,
        // which would close the whole browser window. Browser tabs aren't AX
        // windows, so drive the close through Apple Events, mirroring the activate
        // path used on commit.
        if let bt = row.browserTab, let app = row.app, let window = row.window {
            let tabIndex = bt.index
            let parentTitle = bt.parentTitle
            DispatchQueue.global(qos: .userInitiated).async {
                _ = BrowserTabs.closeTab(at: tabIndex, in: app, window: window, title: parentTitle)
            }
            // Optimistically drop the closed tab from the per-window cache and
            // re-expand so the row vanishes immediately; later tabs' indices shift
            // down naturally because `browserTabRows` re-enumerates the array. The
            // throttled background re-scan reconciles if the close didn't take.
            let key = AXRef(element: window)
            if var cached = browserTabsCache[key], cached.tabs.indices.contains(tabIndex) {
                cached.tabs.remove(at: tabIndex)
                cached.activeIndex = min(cached.activeIndex, max(0, cached.tabs.count - 1))
                cached.fetchedAt = 0
                browserTabsCache[key] = cached
            }
            reExpandBrowserTabs(force: true)
            if baseRows.isEmpty { cancel(); return }
            scheduleVisibleRefresh(after: 0.25)
            return
        }

        // Closing a single window is intentionally NOT recorded for "recently
        // closed": that history is app-level only (an app being quit), captured
        // on termination / ⌘Q — not per window.

        if row.isFullscreen {
            Activator.closeWindow(row)
            cancel()
            return
        }

        recordClosedTombstone(for: row)
        Activator.closeWindow(row)

        // Remove the exact closed window from the canonical set. Match the AX
        // element identity first (CFEqual) so an app with several same-titled
        // (or untitled) windows drops the right row; fall back to the
        // pid+title+hasWindow key only when there's no window ref.
        let removeIdx: Int?
        if let win = row.window {
            removeIdx = baseRows.firstIndex { $0.window.map { CFEqual($0, win) } ?? false }
        } else {
            removeIdx = baseRows.firstIndex { keyMatches($0, (closedPid, row.windowTitle, false)) }
        }
        if let bi = removeIdx {
            baseRows.remove(at: bi)
        }

        // Windows-only mode (⌘`): the panel lists ONE app's windows, so a close
        // must not demote the app to a windowless row or reveal a "no window"
        // glyph — those are multi-app-list concepts. Just drop the closed window
        // and re-refresh scoped to this app (the refresh stays filtered to
        // `windowsOnlyPid`); the last window closing cancels via the refresh.
        if windowsOnlyMode {
            if baseRows.isEmpty {
                cancel()
                return
            }
            refreshDisplay()
            scheduleVisibleRefresh(after: 0.25)
            return
        }

        // Closing this window left no other open window anywhere — the user
        // closed the last one, so dismiss instead of lingering on a demoted
        // windowless row or the empty state. Consult the canonical per-window
        // cache (minus the window just closed, which the pending refresh hasn't
        // dropped yet) rather than `baseRows`: in "Applications only" mode
        // baseRows is collapsed to one row per app and would miss an app's
        // other windows, dismissing while windows remain. Windowless rows don't
        // count — with no window to switch to, the panel has no purpose.
        // Checked before the demotion below so the app isn't inserted as a
        // windowless row only to be torn down a line later.
        let closedWindow = row.window
        let anyWindowRemains = cache.rows(orderedBy: mru.order, filter: activeFilterConfig).contains { r in
            guard let w = r.window else { return false }
            if let cw = closedWindow { return !CFEqual(w, cw) }
            return true
        }
        if !anyWindowRemains {
            cancel()
            return
        }

        // If this was the only window for a regular app, demote the app to a
        // windowless row right now. Otherwise the app visibly vanishes for
        // ~250ms (until the cache refresh + tombstone filter substitute one) —
        // closing the window shouldn't make the app flicker out of the switcher.
        //
        // Insert it at the slot the 250ms cache refresh will ultimately put it
        // in — among the trailing windowless rows, ordered by MRU recency — not
        // at the very end. Appending at the end made a recently-used app jump
        // twice: down to the bottom now, then back up to its MRU slot when the
        // refresh landed.
        //
        // Skip the demotion when the user's filter would hide the app once it's
        // windowless — a per-app "hide when no windows" exception, or the global
        // show-windowless toggle off. For those, vanishing the instant the last
        // window closes is the *correct* behavior; the optimistic row bypasses
        // `CatalogFilter` (it's set on `baseRows` directly, not via
        // `cache.rows()`), so without this gate it would flash on screen until
        // the 250ms refresh re-applied the filter and dropped it.
        if closedApp.activationPolicy == .regular,
           !baseRows.contains(where: { $0.pid == closedPid }),
           CatalogFilter.includes(
               bundleID: closedApp.bundleIdentifier,
               isPlaceholder: false,
               isMinimized: false,
               appHidden: closedApp.isHidden,
               hasWindow: false,
               // Match the active per-shortcut override (if any), like the row
               // reads above and the 250ms refresh below — not the global config.
               activeFilterConfig ?? CatalogFilter.config()
           ) {
            baseRows.insert(
                SwitcherRow(
                    app: closedApp,
                    window: nil,
                    windowTitle: "",
                    isMinimized: false,
                    // Don't claim "no window" yet — the app may be about to hide
                    // itself (Electron apps do). `handleAppHiddenChanged` flips
                    // the row to the hidden glyph the moment it does; otherwise
                    // the next refresh resolves it to a real no-window row.
                    suppressNoWindowGlyph: true
                ),
                at: inactiveInsertionIndex(forPid: closedPid, in: baseRows)
            )
        }

        // A window still exists somewhere (checked above), so the panel stays
        // open. `baseRows` itself can still be empty here in "Applications only"
        // mode — the closed app's other windows live in the cache but aren't
        // separate rows, and the demotion above is filter-gated — in which case
        // `refreshDisplay()` shows the empty state until the 250ms refresh
        // re-collapses the remaining window back in. Safe either way.
        refreshDisplay()

        // Reveal the "no window" glyph on the row we just demoted, after a short
        // grace, so it appears near-instantly instead of waiting on the 250ms
        // refresh below (which rebuilds from the AX cache — a path that lags for
        // the *last*-window close, where the window-destroyed notification often
        // never fires).
        revealNoWindowGlyphAfterGrace(pid: closedPid)
        scheduleVisibleRefresh(after: 0.25)
    }

    /// Flip the suppressed "no window" glyph on after a short, fixed grace. The
    /// optimistic row from `performCloseAction` hides the glyph because the app
    /// might hide itself instead of going windowless (Electron apps do) and we
    /// don't want a no-window→hidden flash. The grace is long enough for such an
    /// app to fire its hide — `isHidden` then goes true and the view paints the
    /// hidden glyph, so we leave the suppression alone — and short enough that
    /// the common case (app simply goes windowless) feels immediate. Purely
    /// time-based: doesn't wait on the AX cache to re-report the window count,
    /// which is the slow path.
    private func revealNoWindowGlyphAfterGrace(pid: pid_t) {
        let gen = revealGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, gen == self.revealGeneration, self.phase == .visible else { return }
            guard let i = self.baseRows.firstIndex(where: {
                $0.pid == pid && $0.window == nil && $0.suppressNoWindowGlyph
            }), let app = self.baseRows[i].app else { return }
            // App hid itself on close — keep suppressing so the hidden glyph
            // (painted live from `isHidden`) shows instead, with no flash.
            if app.isHidden { return }
            self.baseRows[i] = SwitcherRow(
                app: app,
                window: nil,
                windowTitle: "",
                isMinimized: false
            )
            self.refreshDisplay()
        }
    }

    /// Refresh visible rows from the AX cache after a window action. The
    /// `delay` parameter is critical: actions like close / minimize / hide
    /// dispatch async AX requests that take ~100–200ms to propagate. Without
    /// the delay the snapshot fires before the target app updates and reports
    /// the still-present window, re-adding the row that was just locally
    /// removed. Generation token prevents stale apply if the panel was
    /// dismissed in the meantime.
    private func scheduleVisibleRefresh(after delay: TimeInterval = 0) {
        let gen = revealGeneration
        @MainActor func apply() {
            guard gen == revealGeneration, phase == .visible else { return }
            cache.scheduleFullRefresh { [weak self] in
                guard let self, gen == self.revealGeneration, self.phase == .visible else { return }
                let fresh = self.filterQuitting(self.filterClosedTombstones(self.cache.rows(orderedBy: self.mru.order, filter: self.activeFilterConfig)))
                // Windows-only mode (⌘`) is scoped to a single app's windows. A
                // post-action refresh must stay filtered to `windowsOnlyPid` —
                // otherwise it rebuilds from the full multi-app catalog and the
                // panel suddenly shows every app's windows (e.g. after closing a
                // window). `applyWindowsOnlySnapshot` re-sorts and cancels if the
                // app has no windows left.
                if self.windowsOnlyMode {
                    let scoped = self.windowsOnlyPid.map { pid in fresh.filter { $0.pid == pid } } ?? fresh
                    self.applyWindowsOnlySnapshot(scoped)
                    return
                }
                if fresh.isEmpty {
                    // Mirror applyFullSnapshot (#31): a panel already in the
                    // empty state (placeholder, reopen or Handoff rows only) stays up —
                    // e.g. a window-action key on a reopen row schedules this
                    // refresh, which resolves empty. Real rows emptying means
                    // the last window closed — dismiss.
                    if self.rows.allSatisfy({ $0.isPlaceholder || $0.isRecentlyClosed || $0.handoff != nil }) {
                        self.baseRows = []
                        self.refreshDisplay()
                    } else {
                        self.cancel()
                    }
                    return
                }
                // Scoped open: narrow the refreshed snapshot the same way the
                // reveal did — mirroring `applyFullSnapshot`. If the scope
                // empties it, keep the current rows rather than cancelling —
                // a transient empty refresh shouldn't tear the panel down.
                var next = fresh
                if let scope = self.activeScope {
                    next = self.scopeFiltered(next, scope: scope)
                    if next.isEmpty { return }
                }
                // `refreshDisplay` preserves selection by row identity (pid +
                // title + hasWindow). Plain index clamping silently shifts the
                // highlight onto a different window when the fresh snapshot
                // reorders rows (MRU bump after close changing focus is the
                // common trigger), making the next close action hit the wrong
                // window.
                //
                // Re-expand inline browser-tab rows from the warm cache (like
                // `applyFullSnapshot`) — otherwise this refresh would collapse a
                // browser window's tabs back to one row (e.g. after closing a tab,
                // the panel would show just the window until the user re-opened).
                // Then rescan so a tab added/closed since the cache stamp shows.
                // Collapse to one row per app when "Applications only" is on — the
                // reveal paths do this; without it the first in-panel window action's
                // refresh would re-expand the panel to one row per window.
                // Sort through the same pipeline as `applyFullSnapshot`
                // (`applyWindowMRUSort` + `applyBrowserTabMRU`) so a refresh in
                // the window-recency sort doesn't fall back to app-grouped cache
                // order and expanded browser tabs keep their sink/MRU order (#110).
                self.baseRows = self.applyBrowserTabMRU(self.expandBrowserTabs(self.applyApplicationsOnly(self.applyPerAppWindowMRU(self.applyWindowMRUSort(next)))))
                self.refreshDisplay()
                self.scheduleBrowserTabExpansion()
            }
        }
        if delay > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { apply() }
            }
        } else {
            apply()
        }
    }

    /// Index in `rows` at which a freshly-windowless regular app should be
    /// inserted to match the catalog's final order (after windowed/minimized
    /// rows, within the trailing inactive group by MRU recency), so the next
    /// cache refresh keeps it there with no second jump. The group must equal
    /// `statusPriority`'s bucket 2, so gate the hidden term on `sinkHiddenApps`:
    /// with it off a hidden-but-windowed app stays up front, and treating it as
    /// a boundary would insert above it only for the refresh to re-sink past it.
    private func inactiveInsertionIndex(forPid pid: pid_t, in rows: [SwitcherRow]) -> Int {
        let order = mru.order
        let myRank = order.firstIndex(of: pid) ?? Int.max
        let sinkHidden = Preferences.shared.sinkHiddenApps
        for (i, row) in rows.enumerated()
        where ((row.window == nil && !row.isPlaceholder) || (row.isHidden && sinkHidden)) {
            let rank = row.pid.flatMap { order.firstIndex(of: $0) } ?? Int.max
            // First inactive row less recently used than us — sit before it.
            if rank > myRank { return i }
        }
        return rows.count
    }

    private func recordClosedTombstone(for row: SwitcherRow) {
        guard let pid = row.pid else { return }
        let wid = Activator.resolvedWindowID(cached: row.cgWindowID) {
            row.window.map { PrivateAPI.cgWindowId(of: $0) } ?? 0
        }
        // Record even when wid == 0 — title fallback still catches it.
        closedTombstones.append(ClosedWindowSignature(
            pid: pid,
            cgWindowId: wid,
            title: row.windowTitle,
            recordedAt: Date()
        ))
    }

    /// Drops rows whose `(pid, CGWindowID)` — or `(pid, title)` when the AX
    /// id is unavailable — was just locally closed but whose AX destruction
    /// hasn't propagated yet. Tombstones self-clear when the cache no longer
    /// reports the window (cache caught up), or after `tombstoneTTL` for
    /// closes that silently fail.
    /// Drop rows for apps the user just quit (see `quittingPids`) so a refresh
    /// landing during the quit's death gap doesn't re-add the app as a windowless
    /// row. Cleared per-pid on terminate or the safety timeout.
    private func filterQuitting(_ snapshot: [SwitcherRow]) -> [SwitcherRow] {
        if quittingPids.isEmpty { return snapshot }
        return snapshot.filter { row in
            guard let pid = row.pid else { return true }
            return !quittingPids.contains(pid)
        }
    }

    private func filterClosedTombstones(_ snapshot: [SwitcherRow], resolveMissingIDs: Bool = true) -> [SwitcherRow] {
        if closedTombstones.isEmpty { return snapshot }
        let now = Date()
        closedTombstones.removeAll { now.timeIntervalSince($0.recordedAt) >= tombstoneTTL }
        if closedTombstones.isEmpty { return snapshot }

        func signatureMatches(_ sig: ClosedWindowSignature, row: SwitcherRow, rowWid: CGWindowID) -> Bool {
            guard sig.pid == row.pid else { return false }
            if sig.cgWindowId != 0 && rowWid != 0 {
                return sig.cgWindowId == rowWid
            }
            // CGWindowID unavailable on either side — fall back to title.
            // Skip empty titles to avoid hiding sibling untitled windows.
            guard !sig.title.isEmpty else { return false }
            return sig.title == row.windowTitle
        }

        var result: [SwitcherRow] = []
        result.reserveCapacity(snapshot.count)
        var matchedSigIndices = Set<Int>()
        var keptPids = Set<pid_t>()
        // Track each pid whose every row got tombstoned. If a regular app ends
        // up fully hidden (close-last-window race: cache still lists the dying
        // AX window because the destroy hasn't propagated — or, for apps that
        // hide rather than destroy their last window, the *same* window reappears
        // hidden with the same CGWindowID and keeps matching the tombstone), we
        // substitute a windowless row so the app doesn't vanish. `discovery`
        // keeps multiple substitutions in original snapshot order.
        var firstHiddenByPid: [pid_t: (app: NSRunningApplication, discovery: Int)] = [:]
        var discoveryCounter = 0
        for row in snapshot {
            let rowWid = resolveMissingIDs ? Activator.resolvedWindowID(cached: row.cgWindowID) {
                row.window.map { PrivateAPI.cgWindowId(of: $0) } ?? 0
            } : row.cgWindowID
            var suppressed = false
            for (i, sig) in closedTombstones.enumerated() where signatureMatches(sig, row: row, rowWid: rowWid) {
                // A "closed" window that reappears while its app is now
                // hidden was hidden by the app, not destroyed (Electron apps
                // hide on last-window close). Stop suppressing it: keep the
                // real row so its window title survives and it shows as a
                // hidden window, and let the tombstone clear (don't mark it
                // matched) — the close has resolved into a hide.
                if row.isHidden { break }
                matchedSigIndices.insert(i)
                suppressed = true
                break
            }
            if !suppressed {
                result.append(row)
                if let p = row.pid { keptPids.insert(p) }
            } else if let p = row.pid, let a = row.app, firstHiddenByPid[p] == nil {
                firstHiddenByPid[p] = (app: a, discovery: discoveryCounter)
                discoveryCounter += 1
            }
        }
        let placeholders = firstHiddenByPid
            .filter { !keptPids.contains($0.key) && $0.value.app.activationPolicy == .regular }
            .map { $0.value }
            .sorted { $0.discovery < $1.discovery }
        for placeholder in placeholders {
            // Insert at the app's MRU slot in the inactive group, not at the
            // end. Appending made an app whose closed window reappears hidden
            // (same CGWindowID, so the tombstone keeps matching it) jump to the
            // bottom on the post-close refresh even though it should hold the
            // spot the immediate demotion already gave it.
            let row = SwitcherRow(
                app: placeholder.app,
                window: nil,
                windowTitle: "",
                isMinimized: false
            )
            let idx = inactiveInsertionIndex(forPid: placeholder.app.pid, in: result)
            result.insert(row, at: idx)
        }
        // Drop tombstones whose windows the cache no longer reports — the
        // close has fully propagated, so no further protection needed.
        closedTombstones = closedTombstones.enumerated()
            .compactMap { matchedSigIndices.contains($0.offset) ? $0.element : nil }
        return result
    }

    /// Resolve an AX window to one of the AppleScript-scanned windows by screen
    /// geometry: the unique candidate whose edges all sit within `tolerance`
    /// points of `frame`. Returns nil when no candidate matches or two do (two
    /// perfectly stacked same-size windows are genuinely indistinguishable).
    nonisolated static func uniqueBoundsMatch(
        frame: CGRect,
        in candidates: [CGRect?],
        tolerance: CGFloat = 3
    ) -> Int? {
        var hit: Int?
        for (i, c) in candidates.enumerated() {
            guard let c,
                  abs(c.minX - frame.minX) <= tolerance,
                  abs(c.minY - frame.minY) <= tolerance,
                  abs(c.width - frame.width) <= tolerance,
                  abs(c.height - frame.height) <= tolerance else { continue }
            if hit != nil { return nil }
            hit = i
        }
        return hit
    }

    nonisolated static func windowSelectionIndex(
        in rows: [SwitcherRow],
        selected: SwitcherRow
    ) -> Int? {
        guard let selectedWindow = selected.window else { return nil }
        let window = AXRef(element: selectedWindow)
        let selectedTab = selected.browserTab
        var urlMatch: Int?
        var urlMatchCount = 0
        var titleMatch: Int?
        var titleMatchCount = 0
        var indexMatch: Int?
        var activeTab: Int?
        var firstWindowRow: Int?

        for index in rows.indices {
            guard let candidate = rows[index].window,
                  AXRef(element: candidate) == window else { continue }
            if firstWindowRow == nil { firstWindowRow = index }
            if activeTab == nil, rows[index].browserTab?.isActive == true {
                activeTab = index
            }
            guard let selectedTab, let candidateTab = rows[index].browserTab else { continue }
            if candidateTab.index == selectedTab.index { indexMatch = index }
            if !selectedTab.url.isEmpty, candidateTab.url == selectedTab.url {
                urlMatch = index
                urlMatchCount += 1
            }
            if !selected.windowTitle.isEmpty, rows[index].windowTitle == selected.windowTitle {
                titleMatch = index
                titleMatchCount += 1
            }
        }

        if urlMatchCount == 1 { return urlMatch }
        if titleMatchCount == 1 { return titleMatch }
        return indexMatch ?? activeTab ?? firstWindowRow
    }

    /// A row with no process (recently closed, launchable, Handoff) has no window or
    /// pid to follow, so it is found again by identity when rows are inserted above
    /// it. Pure.
    nonisolated static func windowlessSelectionIndex(in rows: [SwitcherRow], selected: SwitcherRow) -> Int? {
        guard selected.pid == nil else { return nil }
        return rows.firstIndex { $0.identity == selected.identity }
    }

    private func selectionKey() -> (pid_t, String, Bool)? {
        guard rows.indices.contains(index), let pid = rows[index].pid else { return nil }
        return (pid, rows[index].windowTitle, rows[index].window != nil)
    }

    private func keyMatches(_ row: SwitcherRow, _ key: (pid_t, String, Bool)) -> Bool {
        row.pid == key.0 && row.windowTitle == key.1 && (row.window != nil) == key.2
    }

    /// The expanded-row index for `window`'s active tab — the row a window-MRU
    /// step should select when the collapsed browser row's title didn't survive
    /// expansion (so `keyMatches` missed), landing on the tab the user left on
    /// instead of snapping to tab 1 (#39). nil when no tab row carries that window
    /// at `activeTabIndex`, so the caller falls back to the pid match. Pure.
    nonisolated static func activeBrowserTabIndex(in rows: [SwitcherRow], window: AXRef, activeTabIndex: Int) -> Int? {
        rows.firstIndex {
            guard let w = $0.window else { return false }
            return AXRef(element: w) == window && $0.browserTab?.index == activeTabIndex
        }
    }

    /// Resolve the active tab from the focused browser window's current AX
    /// title, or nil when the title is ambiguous (two tabs share it) or matches
    /// nothing (the active tab navigated away from its cached title). Nil means
    /// "don't move the marker", leaving the cached active index in place — which
    /// is right for navigation, since navigating a tab never changes its index.
    nonisolated static func activeBrowserTabIndex(tabs: [BrowserTabInfo], windowTitle: String) -> Int? {
        var match: Int?
        for index in tabs.indices where BrowserTabs.windowTitle(windowTitle, matchesTab: tabs[index].title) {
            guard match == nil else { return nil }
            match = index
        }
        return match
    }

    /// Whether raising the window over AX shows the tab at `tabIndex`: the live
    /// window title names that tab and no other. Otherwise `BrowserTabs.commitTab`
    /// selects it over Apple Events. "" (a failed or timed-out read) never raises. Pure.
    nonisolated static func raisesWindowToShowTab(at tabIndex: Int, tabs: [BrowserTabInfo], liveWindowTitle: String) -> Bool {
        activeBrowserTabIndex(tabs: tabs, windowTitle: liveWindowTitle) == tabIndex
    }

    /// Recently closed windows/apps to surface for reopening. `forSearchQuery`
    /// non-nil filters by fuzzy match; nil yields the newest entries. Returns
    /// nothing when the feature is off or in window-only mode. App-only entries
    /// (no document) are skipped when the app is already represented in
    /// `alreadyShown` or is currently running at all — `alreadyShown` comes
    /// from the *filtered* display set, which hides running apps behind hide
    /// rules or Space filters, and a "Reopen X" row must never claim a running
    /// app is quit. Apps the user always-hides are excluded entirely.
    private func recentlyClosedRows(forSearchQuery query: String?, alreadyShown: Set<String>) -> [SwitcherRow] {
        guard Preferences.shared.showRecentlyClosed, !windowsOnlyMode else { return [] }
        let limit = Preferences.shared.recentlyClosedLimit
        let entries: [RecentEntry]
        if let query, !query.isEmpty {
            entries = RecentlyClosedStore.shared.matches(query: query, limit: limit)
        } else {
            entries = RecentlyClosedStore.shared.recent(limit: limit)
        }
        var result: [SwitcherRow] = []
        let exceptions = Preferences.shared.appExceptions
        // Resolved lazily, once, and only when an app-level entry needs it.
        var runningBundleIDs: Set<String>?
        let excludedBundleID = activeFilterConfig?.excludedBundleID
        for entry in entries {
            // The user, or the shortcut's current-app option (#190), excluded this app from
            // the switcher entirely — its reopen rows must not resurface it.
            if exceptions.first(where: { $0.bundleID == entry.bundleID })?.hide == .always { continue }
            if entry.bundleID == excludedBundleID { continue }
            if entry.documentPath == nil {
                if alreadyShown.contains(entry.bundleID) { continue }
                if runningBundleIDs == nil {
                    runningBundleIDs = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
                }
                if runningBundleIDs?.contains(entry.bundleID) == true { continue }
            }
            result.append(SwitcherRow(recentlyClosed: entry))
        }
        return result
    }

    /// The Dock's Handoff suggestion as a row, from the last Dock scan. None when the
    /// feature is off, in window-only mode or a scoped panel, or for an app the user
    /// always hides.
    private func handoffRow() -> SwitcherRow? {
        guard handoffEnabled, !windowsOnlyMode, activeScope == nil,
              let suggestion = DockBadgeReader.shared.handoff else { return nil }
        let hidden = Preferences.shared.appExceptions.first(where: { $0.bundleID == suggestion.bundleID })?.hide == .always
        return hidden ? nil : SwitcherRow(handoff: suggestion)
    }

    /// Put a `first` Handoff row on top of the rows a reveal just built from `baseRows`.
    /// The selection stays on its row, so it still starts on the previous app. A `last`
    /// row waits for `refreshDisplay`, which places it after the recently closed rows.
    private func placeHandoffRow() {
        guard Preferences.shared.handoffPlacement == .first else { return }
        let placed = Self.placingHandoff(handoffRow(), in: rows, index: index, placement: .first)
        guard placed.rows.count != rows.count else { return }
        rows = placed.rows
        index = placed.index
        labels = RowLabels.labels(for: rows)
    }

    /// `rows` with `handoff` placed per `placement`, and `index` moved so it still
    /// points at the same row. No other rows means no Handoff row either, so a quick
    /// tap on an empty panel never opens a page from another device. Pure.
    nonisolated static func placingHandoff(
        _ handoff: SwitcherRow?,
        in rows: [SwitcherRow],
        index: Int,
        placement: HandoffPlacement
    ) -> (rows: [SwitcherRow], index: Int) {
        guard let handoff, !rows.isEmpty else { return (rows, index) }
        switch placement {
        case .off: return (rows, index)
        case .first: return ([handoff] + rows, index + 1)
        case .last: return (rows + [handoff], index)
        }
    }

    /// The rows outside search: running rows, then recently closed rows, then the
    /// Handoff row per `placement`. Pure.
    nonisolated static func combinedRows(
        base: [SwitcherRow],
        recentlyClosed: [SwitcherRow],
        handoff: SwitcherRow?,
        placement: HandoffPlacement
    ) -> [SwitcherRow] {
        placingHandoff(handoff, in: base + recentlyClosed, index: 0, placement: placement).rows
    }

    /// The search rows after the running and launchable matches: the recently closed
    /// matches plus the Handoff row when its app name or device matches, best-first
    /// when `rankBest`. Pure.
    nonisolated static func searchTail(
        closed: [SwitcherRow],
        handoff: SwitcherRow?,
        foldedQuery: String,
        preparedQuery: FuzzyMatch.PreparedQuery,
        rankBest: Bool
    ) -> [SwitcherRow] {
        var tail = closed
        if let handoff,
           FuzzyMatch.matchesFolded(foldedQuery: foldedQuery, foldedAppName: FuzzyMatch.fold(handoff.appName),
                                    foldedWindowTitle: FuzzyMatch.fold(handoff.windowTitle)) {
            tail.append(handoff)
        }
        guard rankBest else { return tail }
        let scores = tail.map {
            FuzzyMatch.scoreFolded(preparedQuery: preparedQuery, foldedAppName: FuzzyMatch.fold($0.appName), foldedWindowTitle: FuzzyMatch.fold($0.windowTitle)) ?? Int.min
        }
        return tail.indices.sorted {
            scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1
        }.map { tail[$0] }
    }

    /// Rebuild the folded-string cache for the current `baseRows` if it went
    /// stale. Called at the top of the search-filter path so each row's name and
    /// title are folded once per row-set change, not once per keystroke.
    private func ensureBaseFolded() {
        guard !baseFoldedValid else { return }
        baseFolded = baseRows.map { (FuzzyMatch.fold($0.appName), FuzzyMatch.fold($0.windowTitle)) }
        baseFoldedValid = true
    }

    /// Pick which matches get the `slots` display slots when the search ran over
    /// a tab-expanded row set ("Search browser tabs"): every canonical window/app
    /// match keeps its slot and the transient tab rows share what's left, order
    /// preserved. Capping the merged list instead would let one browser's tabs
    /// take every slot — a query matching 40 Chrome tabs would silently drop the
    /// Slack row further down — since a tab row also carries its browser's app
    /// name, so ranking doesn't save it either. A query broad enough to match
    /// every open row leaves tabs only the slots their windows already held,
    /// which is fine: a query that broad isn't a tab search.
    nonisolated static func fitSearchSlots(_ matched: [Int], slots: Int, isTabRow: (Int) -> Bool) -> [Int] {
        guard matched.count > slots else { return matched }
        var tabBudget = matched.reduce(into: slots) { budget, idx in
            if !isTabRow(idx) { budget -= 1 }
        }
        var out: [Int] = []
        out.reserveCapacity(slots)
        for idx in matched {
            guard isTabRow(idx) else { out.append(idx); continue }
            guard tabBudget > 0 else { continue }
            tabBudget -= 1
            out.append(idx)
        }
        return out
    }

    /// Single funnel that derives the displayed `rows`/`labels` from the
    /// canonical `baseRows`, honoring the active mode: fuzzy-search filter,
    /// letter-prefix reorder, or plain pass-through. Selection is restored by
    /// identity (then `anchorPid`, then clamped), and the result is pushed to
    /// the panel. Replaces the old `applyPrefixReorder`.
    private func refreshDisplay(resetSelectionToTop: Bool = false, anchorPid: pid_t? = nil) {
        guard phase == .visible else { return }
        let selectedRow: SwitcherRow? = resetSelectionToTop || !rows.indices.contains(index) ? nil : rows[index]
        let key = resetSelectionToTop ? nil : selectionKey()

        if searchActive, !searchQuery.isEmpty {
            // When the transient tab-expansion feature applies, filter over the
            // expanded row set (browser windows → one row per tab) so a query can
            // match background tabs; otherwise the canonical rows. The two arrays
            // are always built together — never cross `srcFolded` with `baseFolded`.
            let useExpanded = searchUsesExpandedTabs
            let srcRows: [SwitcherRow]
            let srcFolded: [(app: String, title: String)]
            if useExpanded {
                ensureSearchExpanded()
                srcRows = searchExpandedRows
                srcFolded = searchExpandedFolded
            } else {
                ensureBaseFolded()
                srcRows = baseRows
                srcFolded = baseFolded
            }
            let foldedQuery = FuzzyMatch.fold(searchQuery)
            // Rank matches best-first (Rank search toggle) instead of catalog order.
            let rankBest = Preferences.shared.fuzzySearchRankBestMatchFirst
            // Strip + arrayize the query once per refresh (it's identical for
            // every row) so scoring a whole row set doesn't re-allocate per row.
            let preparedQuery = FuzzyMatch.prepareQuery(foldedQuery)
            var matched: [Int] = []
            if rankBest {
                // Score every match, then present best-first; ties keep the
                // original (MRU/catalog) order via the index tie-break.
                var scored: [(idx: Int, score: Int)] = []
                scored.reserveCapacity(srcRows.count)
                for i in srcRows.indices {
                    if let s = FuzzyMatch.scoreFolded(preparedQuery: preparedQuery, foldedAppName: srcFolded[i].app, foldedWindowTitle: srcFolded[i].title) {
                        scored.append((idx: i, score: s))
                    }
                }
                scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.idx < $1.idx }
                matched = scored.map(\.idx)
            } else {
                matched.reserveCapacity(srcRows.count)
                for i in srcRows.indices
                where FuzzyMatch.matchesFolded(foldedQuery: foldedQuery, foldedAppName: srcFolded[i].app, foldedWindowTitle: srcFolded[i].title) {
                    matched.append(i)
                }
            }
            // Tab expansion can produce far more rows than there were windows, so
            // the expanded path bounds the result to the slot count that existed
            // before expansion — see `fitSearchSlots` for who gets those slots.
            let ordered = useExpanded
                ? Self.fitSearchSlots(matched, slots: baseRows.count) { srcRows[$0].browserTab != nil }
                : matched
            var newRows: [SwitcherRow] = []
            var newLabels: [String] = []
            newRows.reserveCapacity(ordered.count)
            newLabels.reserveCapacity(ordered.count)
            // Labels are display-suppressed in search mode (see SwitcherView).
            // The non-expanded path keeps its `baseLabels[idx]` (byte-identical
            // to before); the expanded path can't index `baseLabels` (its rows
            // don't map 1:1), so it uses "".
            let sourceLabels = useExpanded ? [] : baseLabels
            for i in ordered {
                newRows.append(srcRows[i])
                newLabels.append(useExpanded ? "" : sourceLabels[i])
            }
            // Launcher: append matching apps that aren't running yet so the user
            // can launch them from the same search. Labels are inert in search
            // mode (the view hides them), so empty strings keep the arrays
            // aligned without affecting display.
            if Preferences.shared.searchIncludesLaunchableApps {
                var runningBundleIDs = Set(baseRows.compactMap { $0.bundleIdentifier })
                // The excluded current app (#190) has no row but still runs.
                if let excludedID = activeFilterConfig?.excludedBundleID {
                    runningBundleIDs.insert(excludedID)
                }
                // `matches` cuts off in scan order, so any pre-scoring limit
                // drops candidates by alphabet rather than by relevance. Ranking
                // therefore scores every match and trims to 8 afterwards. A
                // selective query already scanned the whole index at limit 8, so
                // the ceiling is unchanged (~0.18 ms for 400 apps, measured);
                // what this gives up is the early exit on 1–2 character queries.
                var launchable = InstalledAppsIndex.shared.matches(
                    query: searchQuery,
                    excludingRunning: runningBundleIDs,
                    limit: rankBest ? Int.max : 8
                )
                if rankBest {
                    let scores = launchable.map {
                        FuzzyMatch.scoreFolded(preparedQuery: preparedQuery, foldedAppName: $0.foldedName, foldedWindowTitle: "") ?? Int.min
                    }
                    launchable = launchable.indices.sorted {
                        scores[$0] != scores[$1] ? scores[$0] > scores[$1] : $0 < $1
                    }.prefix(8).map { launchable[$0] }
                }
                for app in launchable {
                    newRows.append(SwitcherRow(launchable: app))
                    newLabels.append("")
                }
            }
            let tail = Self.searchTail(
                closed: recentlyClosedRows(forSearchQuery: searchQuery, alreadyShown: Set(newRows.compactMap { $0.bundleIdentifier })),
                handoff: handoffRow(),
                foldedQuery: foldedQuery,
                preparedQuery: preparedQuery,
                rankBest: rankBest
            )
            for row in tail {
                newRows.append(row)
                newLabels.append("")
            }
            rows = newRows
            labels = newLabels
        } else {
            // Non-search: the displayed set is the running rows plus recently
            // closed entries and the Handoff row. Labels are computed over the whole
            // set so closed apps get their own type-to-jump letter, exactly like
            // running rows; the Handoff row gets none.
            let combined = Self.combinedRows(
                base: baseRows,
                recentlyClosed: recentlyClosedRows(forSearchQuery: nil, alreadyShown: Set(baseRows.compactMap { $0.bundleIdentifier })),
                handoff: handoffRow(),
                placement: Preferences.shared.handoffPlacement
            )
            // Reuse `baseLabels` when nothing was added to keep labels stable.
            let combinedLabels = combined.count == baseRows.count ? baseLabels : RowLabels.labels(for: combined)

            if !letterBuffer.isEmpty {
                let prefix = letterBuffer
                var orderIdx: [Int] = []
                orderIdx.reserveCapacity(combined.count)
                for i in combined.indices where combinedLabels[i].hasPrefix(prefix) { orderIdx.append(i) }
                for i in combined.indices where !combinedLabels[i].hasPrefix(prefix) { orderIdx.append(i) }
                rows = orderIdx.map { combined[$0] }
                labels = orderIdx.map { combinedLabels[$0] }
            } else {
                rows = combined
                labels = combinedLabels
            }
        }

        syncActiveQuickJumpLetters()

        if resetSelectionToTop {
            index = 0
        } else if let selectedRow,
                  let restored = Self.windowSelectionIndex(in: rows, selected: selectedRow) {
            index = restored
        } else if let selectedRow,
                  let restored = Self.windowlessSelectionIndex(in: rows, selected: selectedRow) {
            index = restored
        } else if let key, let restored = rows.firstIndex(where: { keyMatches($0, key) }) {
            index = restored
        } else if let anchorPid, let match = rows.firstIndex(where: { $0.pid == anchorPid }) {
            index = match
        } else {
            index = rows.isEmpty ? 0 : max(0, min(index, rows.count - 1))
        }

        eachSwitcher {
            $0.configure(
                rows: rows,
                labels: displayLabels,
                selectedIndex: index,
                metrics: currentMetrics,
                effective: effective,
                highlightPrefix: searchActive ? "" : letterBuffer,
                searchActive: searchActive,
                searchQuery: searchQuery,
                tabStripItems: tabStripContents,
                tabStripSelectedIndex: tabIndex
            )
        }
        relistWindowShelf()
        presentPanels()
    }

    /// Publish only custom letters that are exact, reachable labels in the
    /// current panel. This is the narrow condition under which HotkeyTap lets a
    /// mapping override a same-key in-panel action such as W = Close.
    private func syncActiveQuickJumpLetters() {
        guard effective.letterHintsEnabled, !searchActive else {
            setActiveQuickJumpLetters([])
            return
        }
        let mappings = Preferences.shared.quickJumpLettersByBundleID
        var active = Set<Character>()
        for (row, label) in zip(rows, labels) {
            guard label.count == 1,
                  let bundleID = row.bundleIdentifier,
                  let mapped = mappings[bundleID],
                  label.first == mapped else { continue }
            active.insert(mapped)
        }
        setActiveQuickJumpLetters(active)
    }

    private func setActiveQuickJumpLetters(_ letters: Set<Character>) {
        guard letters != activeQuickJumpLetters else { return }
        activeQuickJumpLetters = letters
        hotkey.setActiveQuickJumpLetters(letters)
        // Under Secure Event Input the Carbon chords route keys, so re-plan them.
        if secureInputActive { syncNativeHotkeyOverride() }
    }

    // MARK: - Fuzzy search

    /// Push the derived type-to-search flag (this reveal's letter hints off + fuzzy
    /// on) to the tap, so it routes letters the way `handleLetter` reads them.
    private func syncTypeToSearchEnabled() {
        hotkey.setTypeToSearchEnabled(
            !effective.letterHintsEnabled && Preferences.shared.fuzzySearchEnabled
        )
    }

    /// The `browserTabsExpanded` metrics input for the current state. Delegates
    /// to `SwitcherMetrics.reserveTabBand`, the single predicate shared with the
    /// view's shrink loop so the two can't drift.
    private var browserTabsExpandedForMetrics: Bool {
        SwitcherMetrics.reserveTabBand(
            expandAsWindows: effective.expandBrowserTabsAsWindows,
            applicationsOnly: applicationsCollapseActive,
            searchActive: searchActive,
            searchExpandsTabs: Preferences.shared.searchExpandsBrowserTabs)
    }

    /// Build the switcher's metrics from the current reveal's effective settings
    /// (the window shelf builds its own). Single funnel so the `browserTabsExpanded`
    /// rule lives in exactly one place. Screen-independent by design — see `SwitcherMetrics.scale(forPercent:)`.
    private func makeMetrics() -> SwitcherMetrics {
        SwitcherMetrics.forScale(
            SwitcherMetrics.scale(forPercent: effective.panelScalePercent),
            layoutMode: effective.layoutMode,
            fontScale: effective.fontScale.multiplier,
            letterHints: effective.letterHintsEnabled,
            showAppNames: effective.showApplicationNames,
            showWindowTitles: effective.showWindowTitleLabel,
            hoverActionCount: Preferences.shared.enabledHoverActionCount,
            browserTabsExpanded: browserTabsExpandedForMetrics
        )
    }

    /// Recompute `currentMetrics` for the current search state so the preview
    /// label band toggles with `browserTabsExpandedForMetrics`. Called on every
    /// search-mode transition that keeps the panel visible (enter/exit). The
    /// teardown path (`resetSearch`) never re-presents, so it needs no sync.
    private func syncSearchMetrics() {
        guard phase == .visible else { return }
        currentMetrics = makeMetrics()
    }

    private func toggleSearch() {
        if searchActive { exitSearch() } else { enterSearch() }
    }

    private func enterSearch() {
        guard phase == .visible, Preferences.shared.fuzzySearchEnabled, !searchActive else { return }
        // Drop any in-flight letter prefix without re-rendering — we re-render
        // immediately below as the search view.
        letterBufferTimer?.invalidate()
        letterBufferTimer = nil
        letterBuffer = ""
        searchActive = true
        searchQuery = ""
        hotkey.setSearchMode(true)
        if Preferences.shared.searchIncludesLaunchableApps {
            InstalledAppsIndex.shared.ensureFresh()
        }
        // Warm the browser-tab cache so typing can match background tabs. The
        // completion only rebuilds the transient search set and re-renders — it
        // never touches `baseRows` (unlike the pref-on `reExpandBrowserTabs`).
        if searchUsesExpandedTabs {
            // A browser-wide MRU quota can omit whole windows. Scanning the
            // capped rows would prune those live windows from the tab cache.
            let source = browserTabMRUActive ? collapsedBrowserSource() : baseRows
            scanBrowserTabs(rows: source, force: false, wantExpansion: true) { [weak self] in
                guard let self, self.searchActive else { return }
                self.searchExpandedValid = false
                self.refreshDisplay()
            }
        }
        // Reserve the preview label band for transient tab rows (no-op unless the
        // search-tab feature applies). Before refreshDisplay so it uses the new
        // metrics.
        syncSearchMetrics()
        refreshDisplay()
        resyncSecureInputChords()
    }

    private func exitSearch() {
        guard searchActive else { return }
        searchActive = false
        searchQuery = ""
        // Drop the transient tab-expanded set so it can't leak into a later view.
        searchExpandedRows = []
        searchExpandedFolded = []
        searchExpandedValid = false
        hotkey.setSearchMode(false)
        // Restore the non-search metrics (drops the transient tab-row band).
        syncSearchMetrics()
        refreshDisplay()
        resyncSecureInputChords()
    }

    private func handleSearchInput(_ ch: Character) {
        guard searchActive else { return }
        searchQuery.append(ch)
        refreshDisplay(resetSelectionToTop: true)
    }

    private func handleSearchBackspace() {
        guard searchActive else { return }
        if searchQuery.isEmpty {
            exitSearch()
            return
        }
        searchQuery.removeLast()
        refreshDisplay(resetSelectionToTop: true)
    }

    private func resetSearch() {
        searchActive = false
        searchQuery = ""
        stickyOpen = false
        // Drop the transient tab-expanded set here too — teardown is the common
        // end of a search (commit → panel hides), and the rows hold AX window
        // refs that would otherwise linger until the next reveal.
        searchExpandedRows = []
        searchExpandedFolded = []
        searchExpandedValid = false
        hotkey.setSearchMode(false)
    }

    /// ⌘ (or another hold modifier) was released. Normally that commits the
    /// current selection. In `.stayOpen` search mode — or when the firing
    /// shortcut's stay-open option is on and the panel is visible (#77) — the
    /// first release instead detaches the switcher so it persists until
    /// Return / letter-jump / mouse selection; once detached, further modifier
    /// releases are ignored.
    private func handleModifierRelease() {
        if let scopedHoldModifierMask,
           !Self.activeModifierReleased(
               flags: Self.holdFlags(
                   session: CGEventSource.flagsState(.combinedSessionState),
                   hid: CGEventSource.flagsState(.hidSystemState),
                   secureInputActive: secureInputActive
               ),
               mask: scopedHoldModifierMask
           ) { return }
        // Drill-in commits on release: the user picks the highlighted tab the
        // same way releasing ⌘ commits the highlighted app. Bypass the
        // stickyOpen guard that enterTabDrill set for safety against stray
        // commits during the drill.
        if tabDrillActive {
            commitTab()
            return
        }
        if stickyOpen { return }
        if searchActive, Preferences.shared.searchDismissMode == .stayOpen {
            stickyOpen = true
            return
        }
        // Quick-tap stay-open (#91): a chord release landing while still
        // `.primed` (mouse-mapped shortcuts synthesize press+release before the
        // panel appears) reveals + parks instead of committing — but only when
        // BOTH stay-open opt-ins are on (see `quickReleaseParks`). Guard the
        // park on `.visible` like openScoped()/triggerFromGesture(): reveal()
        // can cancel to `.idle` (empty rows) and an unguarded assignment would
        // strand stickyOpen=true into the next session. Benign re-entrancy:
        // the synchronous reveal() can reach the post-present rescue, which
        // re-enters handleModifierRelease and parks via the `.visible` branch
        // first — idempotent.
        if phase == .primed, primedByHeldChord, quickReleaseParksSticky {
            revealTimer?.invalidate()
            revealTimer = nil
            reveal()
            if phase == .visible { stickyOpen = true }
            return
        }
        // Stay-open (#77): only a `.visible` panel parks sticky — a release
        // still in `.primed` keeps the classic quick-tap instant switch.
        if phase == .visible, effective.stayOpenOnRelease {
            stickyOpen = true
            return
        }
        commit()
    }
}

/// Mouse on the window shelf (#211): a tile is a window of the highlighted
/// app, so hover and click steer the window drill, not the app list.
@MainActor
private final class WindowShelfMouse: SwitcherViewDelegate {
    weak var controller: SwitcherController?

    func switcherViewDidHover(index: Int) { controller?.hoverShelfWindow(at: index) }
    func switcherViewDidClick(index: Int) { controller?.commitShelfWindow(at: index) }
    func switcherViewDidInvokeAction(_ action: RowAction, atIndex index: Int) {}
    func switcherViewDidSelectTab(_ index: Int) {}
    func switcherViewDidHoverTab(_ index: Int) {}
}
