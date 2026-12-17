import AppKit
import ApplicationServices

/// One tab of a browser window, backing an inline browser-tab row.
/// `parentTitle` is the parent window's AX title, used to resolve the
/// AppleScript `window N` on commit without a raise (matching
/// `BrowserTabs.tabTitles`/`activateTab`'s name-match path).
struct BrowserTabRef {
    let index: Int
    let parentTitle: String
    let url: String
    let isActive: Bool
}

struct SwitcherRow {
    /// What a row stands for. Most rows are a running app/window; search mode
    /// can also surface not-yet-running apps (`.launchable`) so they can be
    /// launched straight from the switcher, and the Dock's Handoff suggestion
    /// (`.handoff`) opens a page from another device.
    enum Subject {
        case running(NSRunningApplication)
        case launchable(InstalledApp)
        case recentlyClosed(RecentEntry)
        case handoff(HandoffSuggestion)
    }

    let subject: Subject
    let window: AXUIElement?
    /// WindowServer id of `window`, propagated from `WindowInfo`. 0 for rows with
    /// no window (placeholder / launchable / recently-closed / Handoff). Lets MRU sorting
    /// avoid re-resolving the id via `_AXUIElementGetWindow` on every reorder.
    let cgWindowID: CGWindowID
    let windowSize: CGSize?
    let windowTitle: String
    let isMinimized: Bool
    let isFullscreen: Bool
    let isPlaceholder: Bool
    /// Set on the windowless row we synthesize the instant an app's last window
    /// is closed. The app's final resting state isn't known yet — it may stay
    /// windowless or hide itself (Electron apps do the latter) — so the view
    /// suppresses the "no window" glyph until the next cache refresh resolves
    /// it, avoiding a no-window→hidden flash. `isHidden` is read live, so if the
    /// app hides before then the row already shows the hidden glyph.
    let suppressNoWindowGlyph: Bool
    /// In-content `AXTabs` of this row's window (rare; most apps don't expose
    /// it). Drives the AX `\` drill backend for apps that do.
    let tabs: [AXUIElement]
    /// Native macOS window-tab siblings, when this row is the collapsed front
    /// tab of a group (Finder/Terminal/TextEdit/…). Each is a real NSWindow;
    /// the `\` peek lists them and committing one raises that window (selecting
    /// the tab). Empty for ordinary windows and in "expand tabs as windows" mode
    /// (each tab is then its own row).
    let tabWindows: [TabWindowRef]
    /// Non-nil when this row stands for a single browser tab (Safari/Chromium)
    /// surfaced inline among windows — the "expand browser tabs as windows"
    /// mode. `window`/`cgWindowID` point at the *parent* browser window;
    /// `browserTab.index` is the tab's 0-based position and `browserTab.parentTitle`
    /// is the parent window's AX title, used to resolve the AppleScript window on
    /// commit without a raise. Browser tabs aren't separate NSWindows, so there's
    /// no per-tab AX element — activation goes through `BrowserTabs.activateTab`.
    let browserTab: BrowserTabRef?
    /// True when this row is a background tab of a native window-tab group kept
    /// as its own row ("expand tabs as windows"). A tabbed-away window belongs
    /// to no Space — the same signature as an Electron phantom helper — so the
    /// phantom-window filter exempts these rows instead of dropping them.
    let isTabSibling: Bool

    init(
        app: NSRunningApplication,
        window: AXUIElement?,
        windowTitle: String,
        isMinimized: Bool,
        isFullscreen: Bool = false,
        isPlaceholder: Bool = false,
        suppressNoWindowGlyph: Bool = false,
        tabs: [AXUIElement] = [],
        tabWindows: [TabWindowRef] = [],
        cgWindowID: CGWindowID = 0,
        browserTab: BrowserTabRef? = nil,
        isTabSibling: Bool = false,
        windowSize: CGSize? = nil
    ) {
        self.subject = .running(app)
        self.window = window
        self.cgWindowID = cgWindowID
        self.windowSize = windowSize
        self.windowTitle = windowTitle
        self.isMinimized = isMinimized
        self.isFullscreen = isFullscreen
        self.isPlaceholder = isPlaceholder
        self.suppressNoWindowGlyph = suppressNoWindowGlyph
        self.tabs = tabs
        self.tabWindows = tabWindows
        self.browserTab = browserTab
        self.isTabSibling = isTabSibling
    }

    /// Map one enumerated window to its switcher row, carrying its native
    /// window-tab siblings (if any) for the `\` peek. Expansion to one row per
    /// tab is decided upstream in `WindowEnumerator` (it emits one `WindowInfo`
    /// per tab in that mode), so this is always 1:1.
    static func from(app: NSRunningApplication, window w: WindowInfo) -> SwitcherRow {
        SwitcherRow(
            app: app,
            window: w.ref,
            windowTitle: w.title,
            isMinimized: w.isMinimized,
            isFullscreen: w.isFullscreen,
            tabs: w.tabs,
            tabWindows: w.tabWindows,
            cgWindowID: w.cgWindowID,
            isTabSibling: w.isTabSibling,
            windowSize: w.windowSize
        )
    }

    /// A not-yet-running app surfaced in search so it can be launched.
    init(launchable: InstalledApp) {
        self.subject = .launchable(launchable)
        self.window = nil
        self.cgWindowID = 0
        self.windowSize = nil
        self.windowTitle = ""
        self.isMinimized = false
        self.isFullscreen = false
        self.isPlaceholder = false
        self.suppressNoWindowGlyph = false
        self.tabs = []
        self.tabWindows = []
        self.browserTab = nil
        self.isTabSibling = false
    }

    /// A recently closed window/app surfaced in search so it can be reopened.
    init(recentlyClosed entry: RecentEntry) {
        self.subject = .recentlyClosed(entry)
        self.window = nil
        self.cgWindowID = 0
        self.windowSize = nil
        self.windowTitle = entry.title
        self.isMinimized = false
        self.isFullscreen = false
        self.isPlaceholder = false
        self.suppressNoWindowGlyph = false
        self.tabs = []
        self.tabWindows = []
        self.browserTab = nil
        self.isTabSibling = false
    }

    /// The Dock's Handoff suggestion, opened from the switcher. The device model, when
    /// known, is the title.
    init(handoff suggestion: HandoffSuggestion) {
        self.subject = .handoff(suggestion)
        self.window = nil
        self.cgWindowID = 0
        self.windowSize = nil
        self.windowTitle = suggestion.deviceName ?? ""
        self.isMinimized = false
        self.isFullscreen = false
        self.isPlaceholder = false
        self.suppressNoWindowGlyph = false
        self.tabs = []
        self.tabWindows = []
        self.browserTab = nil
        self.isTabSibling = false
    }

    /// A copy of this row with an updated window title, used for in-place title
    /// refresh while the panel is open. No-op for non-window (launchable/recent/Handoff)
    /// subjects since they carry no live window title.
    func withWindowTitle(_ newTitle: String) -> SwitcherRow {
        guard case .running(let app) = subject else { return self }
        return SwitcherRow(
            app: app,
            window: window,
            windowTitle: newTitle,
            isMinimized: isMinimized,
            isFullscreen: isFullscreen,
            isPlaceholder: isPlaceholder,
            suppressNoWindowGlyph: suppressNoWindowGlyph,
            tabs: tabs,
            tabWindows: tabWindows,
            cgWindowID: cgWindowID,
            browserTab: browserTab,
            isTabSibling: isTabSibling,
            windowSize: windowSize
        )
    }

    /// Expand this collapsed browser-window row into one row per tab. Each output
    /// row shows a tab's title and carries its 0-based index plus this window's
    /// title (`parentTitle`) so commit can resolve the AppleScript window without
    /// a raise. No tabs, a non-running subject, or no window → just this row.
    /// A single tab still expands — the tab row carries its URL, which is what
    /// gives the row a favicon (+ the #131 browser badge) instead of the bare
    /// app icon. Pure — no AX messaging.
    func browserTabRows(tabs: [BrowserTabInfo], activeIndex: Int, visible: Range<Int>? = nil) -> [SwitcherRow] {
        browserTabRows(tabs: tabs, activeIndex: activeIndex, indices: visible ?? tabs.indices)
    }

    func browserTabRows<Indices: Sequence>(tabs: [BrowserTabInfo], activeIndex: Int, indices: Indices) -> [SwitcherRow]
        where Indices.Element == Int {
        guard case .running(let app) = subject, window != nil, !tabs.isEmpty else { return [self] }
        let parentTitle = windowTitle
        return indices.map { i in
            let tab = tabs[i]
            return SwitcherRow(
                app: app,
                window: window,
                windowTitle: tab.title,
                isMinimized: isMinimized,
                isFullscreen: isFullscreen,
                cgWindowID: cgWindowID,
                browserTab: BrowserTabRef(
                    index: i,
                    parentTitle: parentTitle,
                    url: tab.url,
                    isActive: i == activeIndex
                ),
                windowSize: windowSize
            )
        }
    }

    /// Which tab indices to expand when a per-window row limit is set (#144):
    /// the first `limit` tabs, slid right just enough to keep the active tab
    /// visible (it becomes the last visible row when it sits beyond the
    /// prefix). `limit <= 0`, or a window already within the limit, keeps
    /// every tab. Pure; indices stay the tabs' original 0-based positions.
    static func visibleTabRange(count: Int, activeIndex: Int, limit: Int) -> Range<Int> {
        guard limit > 0, count > limit else { return 0..<max(count, 0) }
        let active = min(max(activeIndex, 0), count - 1)
        let start = max(0, active - limit + 1)
        return start..<(start + limit)
    }

    /// Lists a tab once when several windows of one browser show it at the same index (Safari repeats
    /// pinned tabs in every window, #195). An active copy always stays: it stands for its window.
    static func droppingMirroredTabs(_ rows: [SwitcherRow]) -> [SwitcherRow] {
        func copy(_ row: SwitcherRow) -> BrowserTabCopy? {
            guard let tab = row.browserTab else { return nil }
            return mirroredTabKey(pid: row.pid, index: tab.index, url: tab.url, title: row.windowTitle)
        }
        var listed = Set(rows.compactMap { $0.browserTab?.isActive == true ? copy($0) : nil })
        return rows.filter { row in
            guard row.browserTab?.isActive == false, let copy = copy(row) else { return true }
            return listed.insert(copy).inserted
        }
    }

    struct BrowserTabCopy: Hashable {
        let pid: pid_t?
        let index: Int
        let url: String
        let title: String
    }

    /// Shared with MRU selection, which must remove mirrors before counting its
    /// quota. Title too: one URL in two Chrome profiles can be two accounts.
    static func mirroredTabKey(pid: pid_t?, index: Int, url: String, title: String) -> BrowserTabCopy? {
        url.isEmpty ? nil : BrowserTabCopy(pid: pid, index: index, url: url, title: title)
    }

    func browserTabRows(tabTitles: [String]) -> [SwitcherRow] {
        browserTabRows(
            tabs: tabTitles.map { BrowserTabInfo(title: $0, url: "") },
            activeIndex: 0
        )
    }

    /// Collapse a browser-tab row back to its parent-window row — the inverse of
    /// `browserTabRows`, reconstructing the window row from the tab's stored
    /// `parentTitle`. Returns `self` for non-tab rows. Lets the controller
    /// re-derive a fresh collapsed source for re-expansion straight from the
    /// displayed rows, rather than keeping a parallel array that can drift.
    func collapsedFromBrowserTab() -> SwitcherRow {
        guard let bt = browserTab, case .running(let app) = subject else { return self }
        return SwitcherRow(
            app: app,
            window: window,
            windowTitle: bt.parentTitle,
            isMinimized: isMinimized,
            isFullscreen: isFullscreen,
            cgWindowID: cgWindowID,
            browserTab: nil,
            windowSize: windowSize
        )
    }

    /// True when this row has a tab group worth peeking with `\` — either native
    /// window-tab siblings or an in-content `AXTabs` group.
    var hasTabs: Bool { tabWindows.count > 1 || tabs.count > 1 }

    /// The backing running application, or `nil` for a launchable/recent/Handoff row.
    var app: NSRunningApplication? {
        if case .running(let app) = subject { return app }
        return nil
    }

    var isLaunchable: Bool {
        if case .launchable = subject { return true }
        return false
    }

    var isRecentlyClosed: Bool {
        if case .recentlyClosed = subject { return true }
        return false
    }

    var recentEntry: RecentEntry? {
        if case .recentlyClosed(let entry) = subject { return entry }
        return nil
    }

    var handoff: HandoffSuggestion? {
        if case .handoff(let suggestion) = subject { return suggestion }
        return nil
    }

    /// "from Mac Studio", the line under a Handoff row's app name.
    var handoffSubtitle: String? {
        guard let handoff else { return nil }
        return handoff.deviceName.map { String(localized: "from \($0)") } ?? String(localized: "from another device")
    }

    /// "Helium from Mac Studio", what VoiceOver reads for a Handoff row.
    var handoffAccessibilityLabel: String? {
        guard let handoff else { return nil }
        return handoff.deviceName.map { String(localized: "\(appName) from \($0)") }
            ?? String(localized: "\(appName) from another device")
    }

    /// `nil` for launchable, recently-closed and Handoff rows (no process).
    var pid: pid_t? { app?.pid }

    /// Value identity of what a row stands for, stable across catalog refreshes
    /// and filtering. The switcher view follows it to recognize a row it already
    /// drew, so a re-layout glides that tile to its new slot instead of swapping
    /// content underneath a tile that stayed put.
    enum Identity: Hashable {
        case window(pid_t, CGWindowID)
        case browserTab(pid_t, CGWindowID, Int)
        case app(pid_t)
        case launchable(String)
        case recentlyClosed(String, String)
        case handoff(String)
    }

    var identity: Identity {
        switch subject {
        case .running(let app):
            let pid = app.pid
            if let tab = browserTab { return .browserTab(pid, cgWindowID, tab.index) }
            return cgWindowID == 0 ? .app(pid) : .window(pid, cgWindowID)
        case .launchable(let installed):
            return .launchable(installed.bundleID)
        case .recentlyClosed(let entry):
            return .recentlyClosed(entry.bundleID, entry.title)
        case .handoff(let suggestion):
            return .handoff(suggestion.bundleID)
        }
    }

    // Steam's CEF helper owns the library window. Keep its PID and bundle
    // ID for actions and app rules, and override only its presentation.
    static func isSteamHelper(_ bundleID: String?) -> Bool {
        bundleID == "com.valvesoftware.steam.helper"
    }

    var appName: String {
        switch subject {
        case .running(let app):
            return Self.isSteamHelper(app.bundleIdentifier) ? "Steam" : (app.localizedName ?? "")
        case .launchable(let installed): return installed.name
        case .recentlyClosed(let entry): return entry.appName
        case .handoff(let suggestion): return suggestion.appName
        }
    }

    var icon: NSImage? {
        switch subject {
        case .running(let app): return app.icon
        case .launchable(let installed): return installed.icon
        case .recentlyClosed(let entry):
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.bundleID) else { return nil }
            return NSWorkspace.shared.icon(forFile: url.path)
        case .handoff(let suggestion):
            return NSWorkspace.shared.icon(forFile: suggestion.appURL.path)
        }
    }

    var bundleIdentifier: String? {
        switch subject {
        case .running(let app): return app.bundleIdentifier
        case .launchable(let installed): return installed.bundleID
        case .recentlyClosed(let entry): return entry.bundleID
        case .handoff(let suggestion): return suggestion.bundleID
        }
    }

    /// Whether the backing app is hidden. Always false for non-running rows.
    var isHidden: Bool { app?.isHidden ?? false }

    /// System UI agents that host permission/consent windows. Their process
    /// name and icon are cryptic, so these rows are presented with the window
    /// title and the System Settings icon instead.
    ///
    /// `UserNotificationCenter` is the big one — it hosts the bulk of TCC
    /// prompts (camera, microphone, screen recording, files & folders,
    /// automation, contacts, …), so covering it handles "other" permission
    /// windows beyond the accessibility alert. The rest cover the cases that
    /// have their own host process.
    static let systemDialogHosts: Set<String> = [
        "com.apple.UserNotificationCenter",
        "com.apple.accessibility.universalAccessAuthWarn", // "control this computer" accessibility alert
        "com.apple.SecurityAgent",                          // password / authorization prompts
        "com.apple.coreservices.uiagent",                   // quarantine / "downloaded app" consent
        "com.apple.CoreServicesUIAgent",                    // older id variant, kept defensively
    ]

    var isSystemDialog: Bool {
        guard let bundleID = bundleIdentifier else { return false }
        return Self.systemDialogHosts.contains(bundleID)
    }

    var displayTitle: String {
        if isPlaceholder { return appName }
        if case .recentlyClosed(let entry) = subject {
            return entry.title.isEmpty ? appName : entry.title
        }
        if let handoffSubtitle { return handoffSubtitle }
        if window == nil { return appName }
        return windowTitle.isEmpty ? appName : windowTitle
    }

    /// The window-title portion only — falls back to `appName` when the window title
    /// is empty (e.g. PWAs whose AX title is blank). Used by the "Show application
    /// names" = off path. Windowless rows and placeholders return "", except a
    /// Handoff row, which returns its subtitle.
    var windowTitleText: String {
        if isPlaceholder { return "" }
        // Mirror `displayTitle`'s fallback: a recently-closed entry with a blank
        // title (e.g. an app-level reopen recorded on ⌘Q) keeps the app name so the
        // Previews layout — which renders this verbatim with no "Reopen" fallback —
        // never shows a fully blank tile.
        if case .recentlyClosed(let entry) = subject {
            return entry.title.isEmpty ? appName : entry.title
        }
        if let handoffSubtitle { return handoffSubtitle }
        if window == nil { return "" }
        return windowTitle.isEmpty ? appName : windowTitle
    }

    /// Text for the dedicated app-name slot (List right column, Grid name-under-
    /// icon). Empty when the user hid application names. The single source of this
    /// rule so the layouts can't drift; dialog rows handle their own label inline.
    func appNameSlot(showAppNames: Bool) -> String {
        showAppNames ? appName : ""
    }

    /// Text for the primary title slot: the full `displayTitle` when app names are
    /// shown, or the window-title-only `windowTitleText` when hidden (so hiding
    /// names never re-surfaces the app name as a title). Shared by List and Previews.
    func titleSlot(showAppNames: Bool) -> String {
        showAppNames ? displayTitle : windowTitleText
    }

    /// Title line for the Previews tile, which has no dedicated app-name slot
    /// (List/Grid do): prefixes the app name when names are shown so tiles of
    /// different apps are tellable apart (#125). Browser tabs keep the bare tab
    /// title (the app would repeat on every sibling tab) and system dialogs keep
    /// the window title (their process name is cryptic).
    func previewTitleSlot(showAppNames: Bool) -> String {
        guard showAppNames, browserTab == nil, !isSystemDialog else {
            return titleSlot(showAppNames: showAppNames)
        }
        let title = windowTitleText
        guard !title.isEmpty, title != appName else { return displayTitle }
        return appName + " — " + title
    }
}

/// Cached System Settings app icon, used for system permission/dialog rows.
@MainActor
enum SystemSettingsIcon {
    static let image: NSImage? = {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.systempreferences") {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "gearshape.fill", accessibilityDescription: "System Settings")
    }()
}
