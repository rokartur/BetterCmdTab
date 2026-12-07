import AppKit
@preconcurrency import ApplicationServices
import Carbon.HIToolbox
import os

/// Direction for moving a window between displays or Spaces.
enum MoveDirection {
    case left, right, up, down
}

/// Lightweight window arrangement applied to the highlighted window without
/// leaving the switcher — tile to a screen half or corner quarter, fill the
/// screen, or recenter. Pure AX frame writes (position + size); no private
/// APIs, no window-manager entitlements. Computed against the window's current
/// screen `visibleFrame` so the menu bar / Dock are never covered.
enum WindowArrangement {
    case tileLeftHalf
    case tileRightHalf
    case tileTopHalf
    case tileBottomHalf
    case tileTopLeft
    case tileTopRight
    case tileBottomLeft
    case tileBottomRight
    case maximize
    case center

    /// Side a repeated-press width cycle applies to, or nil if this arrangement
    /// isn't a left/right half (top/bottom halves, corners and maximize/center never width-cycle).
    var cyclingSide: TileSide? {
        switch self {
        case .tileLeftHalf: return .left
        case .tileRightHalf: return .right
        default: return nil
        }
    }

    /// Target Cocoa frame for `window` on `screen`, given the window's current
    /// size (used by `.center`, which preserves size). `nil` arguments fall back
    /// to the visible frame. Pure function so it can be unit-tested.
    /// Cocoa coordinates are bottom-left origin, so "top" tiles sit at `midY`.
    static func frame(for arrangement: WindowArrangement, visibleFrame v: CGRect, windowSize: CGSize) -> CGRect {
        switch arrangement {
        case .tileLeftHalf:
            return CGRect(x: v.minX, y: v.minY, width: v.width / 2, height: v.height)
        case .tileRightHalf:
            return CGRect(x: v.midX, y: v.minY, width: v.width / 2, height: v.height)
        case .tileTopHalf:
            return CGRect(x: v.minX, y: v.midY, width: v.width, height: v.height / 2)
        case .tileBottomHalf:
            return CGRect(x: v.minX, y: v.minY, width: v.width, height: v.height / 2)
        case .tileTopLeft:
            return CGRect(x: v.minX, y: v.midY, width: v.width / 2, height: v.height / 2)
        case .tileTopRight:
            return CGRect(x: v.midX, y: v.midY, width: v.width / 2, height: v.height / 2)
        case .tileBottomLeft:
            return CGRect(x: v.minX, y: v.minY, width: v.width / 2, height: v.height / 2)
        case .tileBottomRight:
            return CGRect(x: v.midX, y: v.minY, width: v.width / 2, height: v.height / 2)
        case .maximize:
            return v
        case .center:
            // Keep the window's size (clamped to the visible frame) and center it.
            let w = min(windowSize.width, v.width)
            let h = min(windowSize.height, v.height)
            return CGRect(x: v.minX + (v.width - w) / 2, y: v.minY + (v.height - h) / 2, width: w, height: h)
        }
    }

    // MARK: - Repeated-press width cycle (½ → ⅔ → ⅓)

    enum TileSide { case left, right }

    /// Width fractions a left/right tile steps through on repeated presses when
    /// "cycle tile widths" is on: half → two-thirds → one-third → half…
    static let widthCycle: [CGFloat] = [1.0 / 2.0, 2.0 / 3.0, 1.0 / 3.0]

    /// Full-height tile flush to `side` at width `fraction` of the visible frame.
    static func tileFrame(side: TileSide, fraction: CGFloat, visibleFrame v: CGRect) -> CGRect {
        let w = v.width * fraction
        let x = side == .left ? v.minX : v.maxX - w
        return CGRect(x: x, y: v.minY, width: w, height: v.height)
    }

}

/// Tracks the repeated-press width cycle (½ → ⅔ → ⅓) per window so it advances
/// reliably on *every* window — including apps that don't honor an exact AX size
/// write (min/max constraints, character-cell increments, fixed-height panels).
/// Earlier logic re-derived the position from the window's resulting frame, so a
/// window that landed even slightly off "full-height flush half" looked untiled
/// and the cycle reset to ½ on each press. We instead remember the index we last
/// applied and advance it whenever the same window is tiled to the same side.
@MainActor
enum TileCycler {
    private static var lastWindowId: CGWindowID = 0
    private static var lastSide: WindowArrangement.TileSide?
    private static var lastIndex = 0

    /// Clear cycle state so the next tile press restarts at ½. Called when a
    /// non-cycling arrangement (anything but a left/right half) intervenes — so
    /// tile-left → maximize → tile-left restarts at ½ rather than resuming a
    /// stale index — and used as a test seam.
    static func reset() {
        lastWindowId = 0
        lastSide = nil
        lastIndex = 0
    }

    /// Width fraction to apply for tiling `windowId` to `side`. Re-tiling the same
    /// window to the same side steps through `WindowArrangement.widthCycle`; a
    /// different window, a different side, or the first press starts at ½.
    /// `windowId == 0` means the window id couldn't be resolved (see
    /// `PrivateAPI.cgWindowId`); treat it as non-continuable so two distinct
    /// unidentifiable windows never inherit each other's cycle position.
    static func nextFraction(windowId: CGWindowID, side: WindowArrangement.TileSide) -> CGFloat {
        let cycle = WindowArrangement.widthCycle
        let continuing = windowId != 0 && side == lastSide && windowId == lastWindowId
        let index = continuing ? (lastIndex + 1) % cycle.count : 0
        lastWindowId = windowId
        lastSide = side
        lastIndex = index
        return cycle[index]
    }
}

/// Remembers each window's frame from BEFORE its most recent arrange / move so a
/// "restore previous size" chord (⌃⌘⌫ by default) can put it back — e.g.
/// maximize → tile-left → restore returns the maximized frame. Keyed by
/// `CGWindowID` (stable across AX calls, the same key `TileCycler` uses).
/// `wasFullscreen` is captured too, so restoring a window that was in native full
/// screen re-enters full screen instead of merely resizing. Pure state container
/// so the save/restore decision is unit-testable.
@MainActor
enum PreviousFrameStore {
    struct Saved: Equatable {
        let cocoaRect: CGRect
        let wasFullscreen: Bool
    }
    private static var frames: [CGWindowID: Saved] = [:]
    /// Cap so a long session can't grow the table unbounded. Window ids are
    /// recycled by the WindowServer, so an evicted entry only costs one missed
    /// restore; eviction is arbitrary-key (a stale id is as good as any to drop).
    static let maxEntries = 64

    static func save(windowId: CGWindowID, cocoaRect: CGRect, wasFullscreen: Bool) {
        guard windowId != 0 else { return }
        if frames[windowId] == nil, frames.count >= maxEntries, let victim = frames.keys.first {
            frames.removeValue(forKey: victim)
        }
        frames[windowId] = Saved(cocoaRect: cocoaRect, wasFullscreen: wasFullscreen)
    }

    static func saved(for windowId: CGWindowID) -> Saved? {
        windowId == 0 ? nil : frames[windowId]
    }

    /// Test seam / cleanup.
    static func reset() { frames.removeAll() }
}

/// Layout-correct virtual keycode for the character "w", backing the synthetic
/// ⌘W close fallback in `Activator`. Hardware keycode 13 types 'w' only on
/// QWERTY/QWERTZ — on French AZERTY it types 'z' (so a posted ⌘13 performs Undo
/// in the target app) and on Dvorak ',' — so the keycode is resolved against
/// the current layout via `KeyboardLayout` and cached until the user switches
/// layouts. The cache is lock-guarded, but resolution reads Text Input Source
/// APIs that are main-thread only, so `current()` forces itself onto the main
/// thread; callers sit behind 50–450 ms sleeps, far off the ⌘Tab hot path.
private enum CloseKeycode {
    private static let cached = OSAllocatedUnfairLock<CGKeyCode?>(initialState: nil)
    private static let observerInstalled = OSAllocatedUnfairLock<Bool>(initialState: false)

    static func current() -> CGKeyCode {
        // `KeyboardLayout` / `installObserverIfNeeded` touch Text Input Source
        // APIs (TISCopyCurrentKeyboardInputSource), which abort under the Main
        // Thread Checker when run off-main. The close fallback can reach here
        // from a detached task, so hop to main to resolve. Normally already on
        // main (Activator.closeWindow resolves before dispatching), so the
        // common path takes no hop.
        if Thread.isMainThread { return resolve() }
        return DispatchQueue.main.sync { resolve() }
    }

    private static func resolve() -> CGKeyCode {
        installObserverIfNeeded()
        if let hit = cached.withLock({ $0 }) { return hit }
        // Scan the layout for the key that types an unmodified 'w'; fall back
        // to ANSI W (13) when none does (e.g. an IME with no key-layout data).
        let resolved = KeyboardLayout.activeKeyCode(typing: "w") ?? 13
        cached.withLock { $0 = resolved }
        return resolved
    }

    private static func installObserverIfNeeded() {
        let shouldInstall = observerInstalled.withLock { installed -> Bool in
            if installed { return false }
            installed = true
            return true
        }
        guard shouldInstall else { return }
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
            object: nil,
            queue: .main
        ) { _ in cached.withLock { $0 = nil } }
    }
}

enum Activator {
    private static let finderBundleID = "com.apple.finder"

    /// The app that was frontmost when `hideAllApps()` last ran, so `showAllApps()`
    /// can raise it back on top (the window the user hid everything from). Pid for
    /// the same-session fast path, bundleID as a fallback if the app was relaunched.
    /// Nil once consumed or when nothing qualified.
    private static let lastHideFrontmost = OSAllocatedUnfairLock<(pid: pid_t, bundleID: String?)?>(
        initialState: nil
    )

    /// Pure: choose which running pid `showAllApps()` should raise last, given the
    /// remembered hide-time identity and the live running set. Match by pid first
    /// (same session — but only if the bundleID still agrees, guarding pid reuse),
    /// then by bundleID (app relaunched under a new pid). Returns nil when nothing
    /// was remembered or it's gone, so the caller leaves focus as-is. Operates on
    /// plain tuples so it's unit-testable without `NSRunningApplication`.
    static func showAllRaisePid(
        remembered: (pid: pid_t, bundleID: String?)?,
        running: [(pid: pid_t, bundleID: String?, terminated: Bool)]
    ) -> pid_t? {
        guard let remembered else { return nil }
        if let hit = running.first(where: { $0.pid == remembered.pid && !$0.terminated }),
           remembered.bundleID == nil || hit.bundleID == remembered.bundleID {
            return hit.pid
        }
        if let bid = remembered.bundleID {
            return running.first(where: { $0.bundleID == bid && !$0.terminated })?.pid
        }
        return nil
    }

    /// Focus the app with the given bundle ID, launching it if it isn't running.
    /// Backs the direct-activation hotkeys (jump straight to a chosen app).
    @MainActor
    static func activateOrLaunch(bundleID: String) {
        let instances = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
        if Preferences.shared.directActivationCyclesWindows, let active = instances.first(where: \.isActive) {
            return raiseNextWindow(pid: active.pid)
        }
        if let running = instances.first { return activateApp(running) }
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return }
        beginActivation()
        openActivating(url, bundleID: bundleID)
    }

    /// A repeat press (#217): the window it raised and its place in the run.
    typealias CyclePress = (wid: CGWindowID, step: Int)

    /// The last repeat press, so the next one continues the run while its window is in front.
    @MainActor private static var lastCyclePress: CyclePress?

    /// AX cannot send a window back, so each press raises one further down the stack
    /// (`cycleTarget`); raising the second window every time would trade the front two.
    @MainActor
    private static func raiseNextWindow(pid: pid_t) {
        let gen = beginActivation()
        let last = lastCyclePress
        activationQueue.async {
            guard isCurrentActivation(gen) else { return }
            let windows = appWindows(pid: pid)
            let ids = windows.map { PrivateAPI.cgWindowId(of: $0) }
            let press = cycleTarget(frontToBack: onscreenWindowIDs(pid: pid), axWindowIDs: Set(ids), last: last)
            DispatchQueue.main.async {
                guard isCurrentActivation(gen), let live = NSRunningApplication(processIdentifier: pid) else { return }
                guard let press, let index = ids.firstIndex(of: press.wid) else { return activateApp(live) }
                lastCyclePress = press
                focusRunning(app: live, window: windows[index], wid: press.wid, isMinimized: false, generation: gen, completion: {})
            }
        }
    }

    /// Press `step` of a run raises the window `step` places back, capped at the rearmost: a run
    /// walks its starting order like ⌘` (B, C, A from A, B, C). Nil below two raisable windows.
    static func cycleTarget(frontToBack: [CGWindowID], axWindowIDs: Set<CGWindowID>, last: CyclePress?) -> CyclePress? {
        let visible = frontToBack.filter { axWindowIDs.contains($0) }
        guard visible.count > 1 else { return nil }
        let step = last.map { $0.wid == visible[0] ? $0.step + 1 : 1 } ?? 1
        return (visible[min(step, visible.count - 1)], step)
    }

    /// The app's on-screen windows, front to back, from one `.optionOnScreenOnly` copy;
    /// `snapshotCGWindowMap().zOrder` holds the same order but also copies `.optionAll`.
    private static func onscreenWindowIDs(pid: pid_t) -> [CGWindowID] {
        guard let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [NSDictionary] else { return [] }
        var ids: [CGWindowID] = []
        for entry in entries {
            guard (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let number = entry[kCGWindowNumber as String] as? Int,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict),
                  WindowEnumerator.cgWindowBucket(
                      layer: (entry[kCGWindowLayer as String] as? Int) ?? 0,
                      alpha: (entry[kCGWindowAlpha as String] as? Double) ?? 1,
                      width: rect.width, height: rect.height) == .normal else { continue }
            ids.append(CGWindowID(number))
        }
        return ids
    }

    private static func appWindows(pid: pid_t) -> [AXUIElement] {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var windows: AnyObject?
        let error = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windows)
        if error != .success {
            Log.activator.debug("window cycle: AXWindows failed for pid \(pid): AXError \(error.rawValue)")
        }
        // A window element does not inherit the app's timeout, and every id lookup is a round trip.
        let elements = windows as? [AXUIElement] ?? []
        for element in elements { AXUIElementSetMessagingTimeout(element, 0.25) }
        return elements
    }

    @MainActor
    static func activateApp(
        _ app: NSRunningApplication,
        completion: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        let gen = beginActivation()
        if app.isHidden {
            app.unhide()
        }
        let pid = app.pid
        activationQueue.async {
            guard isCurrentActivation(gen) else {
                DispatchQueue.main.async { completion() }
                return
            }
            let axApp = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(axApp, 0.1)
            var windowsValue: AnyObject?
            AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue)
            let windows = (windowsValue as? [AXUIElement]) ?? []
            var firstMinimized: AXUIElement?
            var hasVisibleWindow = false
            for window in windows {
                AXUIElementSetMessagingTimeout(window, 0.25)
                var minimizedValue: AnyObject?
                AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedValue)
                if (minimizedValue as? Bool) == true {
                    if firstMinimized == nil { firstMinimized = window }
                } else {
                    hasVisibleWindow = true
                    break
                }
            }
            guard isCurrentActivation(gen) else {
                DispatchQueue.main.async { completion() }
                return
            }
            if !hasVisibleWindow, let firstMinimized {
                AXUIElementSetAttributeValue(firstMinimized, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            DispatchQueue.main.async {
                guard isCurrentActivation(gen) else {
                    completion()
                    return
                }
                guard let live = NSRunningApplication(processIdentifier: pid) else {
                    completion()
                    return
                }
                bringToFront(live)
                completion()
            }
        }
    }

    /// `instantSpace`: when the target window lives on another Space or in full
    /// screen, jump there with no slide animation (private SkyLight) before
    /// raising. No-op when the window is already on the current Space.
    @MainActor
    static func activate(
        _ row: SwitcherRow,
        instantSpace: Bool = false,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        switch row.subject {
        case .launchable(let installed):
            launch(installed)
            completion()
        case .running(let app):
            activateRunning(
                app: app,
                window: row.window,
                cachedWid: row.cgWindowID,
                isMinimized: row.isMinimized,
                instantSpace: instantSpace,
                completion: completion
            )
        case .recentlyClosed(let entry):
            reopen(entry, completion: completion)
        case .handoff(let suggestion):
            assertionFailure("Handoff rows commit through SwitcherController.activation(for:)")
            _ = openHandoff(suggestion)
            completion()
        }
    }

    /// Press the Dock's Handoff item, which opens the suggestion on this Mac. The
    /// suggestion is forgotten whatever the result, so a ⌘Tab within the 1 s scan
    /// throttle never shows a used or dead tile again.
    @MainActor
    static func openHandoff(_ suggestion: HandoffSuggestion) -> AXError {
        beginActivation()
        let result = AXUIElementPerformAction(suggestion.element, kAXPressAction as CFString)
        DockBadgeReader.shared.dropHandoff()
        if result == .cannotComplete {
            Log.activator.info("Handoff press timed out for \(suggestion.bundleID, privacy: .public)")
        } else if result != .success {
            Log.activator.error("Handoff press failed for \(suggestion.bundleID, privacy: .public): AXError \(result.rawValue)")
        }
        return result
    }

    /// A timeout means the Dock was busy, not that the press was lost.
    static func handoffPressOpened(_ result: AXError) -> Bool {
        result == .success || result == .cannotComplete
    }

    /// Launch a not-yet-running app discovered by `InstalledAppsIndex`.
    @MainActor
    private static func launch(_ installed: InstalledApp) {
        beginActivation()
        openActivating(installed.url, bundleID: installed.bundleID)
    }

    /// Reopen a recently closed (i.e. quit) app: relaunch it, or activate it if
    /// it's somehow already running again (opening a fresh window when it has
    /// none, so the "Reopen" verb always produces a window). Recently-closed
    /// entries are app-level only, so there's no per-document/window restore here.
    @MainActor
    private static func reopen(
        _ entry: RecentEntry,
        completion: @escaping @MainActor @Sendable () -> Void = {}
    ) {
        if let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: entry.bundleID).first {
            activateApp(running, completion: completion)
            return
        }
        beginActivation()
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: entry.bundleID) {
            openActivating(url, bundleID: entry.bundleID)
        }
        completion()
    }

    /// Monotonic id of the latest windowed activation. The deferred re-assert
    /// and focus-verify closures capture it at schedule time and bail once a
    /// newer activation starts, so rapid successive switches (fast ⌘⇥ taps,
    /// ⌘` cycling) can't have an older activation's late re-assert yank focus
    /// from the newer target — the frontmost-pid guard alone can't catch that
    /// when both targets belong to the same app. Activations begin on main, while
    /// AX work and final verification read the generation on the serial activation
    /// queue, so the generation itself remains lock-protected.
    /// A future call site must not silently turn the stale-focus guard into a
    /// Swift data race.
    private static let activationGeneration = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private static let activationQueue = DispatchQueue(
        label: "BetterCmdTab.activation",
        qos: .userInitiated
    )

    @discardableResult
    static func beginActivation() -> UInt64 {
        activationGeneration.withLock { value in
            value &+= 1
            return value
        }
    }

    static func isCurrentActivation(_ generation: UInt64) -> Bool {
        activationGeneration.withLock { $0 == generation }
    }

    @MainActor
    private static func activateRunning(
        app: NSRunningApplication,
        window: AXUIElement?,
        cachedWid: CGWindowID,
        isMinimized: Bool,
        instantSpace: Bool,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        let gen = beginActivation()

        if app.isHidden {
            app.unhide()
        }

        guard let window else {
            bringToFront(app)
            completion()
            return
        }

        let wid = resolvedWindowID(cached: cachedWid) { PrivateAPI.cgWindowId(of: window) }

        // Our own window (Settings): only raise it. Making it key while the switcher panel
        // holds key hands key over during a transient app deactivation, and AppKit then
        // draws the window inactive (gray sidebar) for good. The panel's order-out passes key.
        if app.pid == getpid(), let own = NSApp.windows.first(where: { $0.windowNumber == Int(wid) }) {
            if own.isMiniaturized { own.deminiaturize(nil) }
            own.orderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            completion()
            return
        }

        // Jump to the window's Space instantly (no slide) before raising. Arm
        // the Space-change observer before posting the synthetic Dock swipe, or
        // a fast Space transition can beat the observer and incur the timeout.
        if instantSpace && wid != 0 && switchSpaceThenActivate(windowID: wid, body: {
                guard isCurrentActivation(gen) else { return completion() }
                focusRunning(app: app, window: window, wid: wid, isMinimized: isMinimized, generation: gen, completion: completion)
            }) {
            return
        }
        focusRunning(app: app, window: window, wid: wid, isMinimized: isMinimized, generation: gen, completion: completion)
    }

    /// Order matches process activation first (synchronous path via
    /// NSRunningApplication.activate), then per-window raise via AX + SLPS.
    /// `NSWorkspace.openApplication` was racing: its async completion fired
    /// after our raise and overrode focus with the app's last-active window.
    @MainActor
    private static func focusRunning(
        app: NSRunningApplication,
        window: AXUIElement,
        wid: CGWindowID,
        isMinimized: Bool,
        generation gen: UInt64,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        let pid = app.pid
        activateProcess(app)

        let applyFocus: @Sendable () -> Void = {
            defer { DispatchQueue.main.async { completion() } }
            guard isCurrentActivation(gen) else { return }
            AXUIElementSetMessagingTimeout(window, 0.2)
            if isMinimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            guard isCurrentActivation(gen) else { return }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            if wid != 0 {
                PrivateAPI.raiseWindow(pid: pid, wid: wid)
            }
            guard isCurrentActivation(gen) else { return }
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            movePointerToDisplayIfEnabled(of: wid, generation: gen)
        }
        if pid == getpid() { applyFocus() } else { activationQueue.async(execute: applyFocus) }

        // `activateProcess` (NSRunningApplication.activate) brings the app forward
        // asynchronously; its effect can land *after* the writes above and
        // re-select the app's last-used window — the app then shows active in the
        // menu bar while our target window never takes key focus (the intermittent
        // "switched app but wrong/no window focused" bug). Re-assert raise + focus
        // once activation has settled, but only while our target is still frontmost
        // so we never yank focus the user may have since moved elsewhere.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            guard isCurrentActivation(gen),
                  NSWorkspace.shared.frontmostApplication?.pid == pid else { return }
            let reassert: @Sendable () -> Void = {
                guard isCurrentActivation(gen) else { return }
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                if pid != getpid() {
                    verifyFocusSettled(window: window, wid: wid, pid: pid, generation: gen)
                }
            }
            if pid == getpid() { reassert() } else { activationQueue.async(execute: reassert) }
        }
    }

    /// Last line of defense for the async-activation focus race: ~0.2s after
    /// activation, read the app's focused window OFF-main and — only when focus
    /// visibly settled somewhere else — repeat the raise + focus writes once on
    /// main. The 0.08s re-assert above can itself lose to a slow
    /// `NSRunningApplication.activate` landing after it; this catches that tail.
    /// Happy path costs a single off-main AX read (no writes, no main-thread
    /// work). The generation + frontmost guards drop the retry when the user
    /// (or a newer activation) has since moved focus deliberately.
    private static func verifyFocusSettled(window: AXUIElement, wid: CGWindowID, pid: pid_t, generation: UInt64) {
        activationQueue.asyncAfter(deadline: .now() + 0.12) {
            let focused = focusedWindow(pid: pid)
            let focusedWid = focused.map { PrivateAPI.cgWindowId(of: $0) } ?? 0
            let sameElement = focused.map { CFEqual($0, window) } ?? false
            if focusSettled(targetWid: wid, focusedWid: focusedWid, sameElement: sameElement) { return }
            DispatchQueue.main.async {
                guard isCurrentActivation(generation),
                      NSWorkspace.shared.frontmostApplication?.pid == pid else { return }
                activationQueue.async {
                    guard isCurrentActivation(generation) else { return }
                    AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                    if wid != 0 { PrivateAPI.raiseWindow(pid: pid, wid: wid) }
                    AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
                    AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
                }
            }
        }
    }

    /// The WindowServer id to raise: the id cached at enumeration time
    /// (`SwitcherRow.cgWindowID`), else the live `_AXUIElementGetWindow` resolve.
    /// A window keeps its id for life, and the live resolve is a synchronous round
    /// trip to the target's AX server: on main it blocked the commit for up to the
    /// AX timeout while the target was busy or napped, holding the panel on screen
    /// after ⌘ release. Chromium/Electron also invalidate AX elements, so the live
    /// resolve can return 0 where the cached id still raises via SLPS.
    static func resolvedWindowID(cached: CGWindowID, live: () -> CGWindowID) -> CGWindowID {
        cached != 0 ? cached : live()
    }

    /// Pure decision core of `verifyFocusSettled`, split out for unit tests:
    /// did focus land on the target window? Compare by CGWindowID when both
    /// sides resolved one; otherwise fall back to AX element identity. An
    /// unresolved focused window with no element match reads as "not settled" —
    /// the retry's own guards keep a false negative harmless.
    static func focusSettled(targetWid: CGWindowID, focusedWid: CGWindowID, sameElement: Bool) -> Bool {
        if targetWid != 0, focusedWid != 0 { return focusedWid == targetWid }
        return sameElement
    }

    /// Activate a specific tab inside `window`. Same window-bringing steps as
     /// `activateRunning`, then press the tab's AX element so the host app
     /// selects it. Some browsers (Chrome, Arc) respond to `kAXPressAction`;
     /// others (Safari for non-current tabs) only flip selection via the
     /// `kAXSelectedAttribute` write. Try the press first, then the attribute —
     /// neither call short-circuits, so doing both is safe.
    @MainActor
    static func activateTab(
        in app: NSRunningApplication,
        window: AXUIElement,
        tab: AXUIElement,
        cachedWid: CGWindowID = 0,
        isMinimized: Bool,
        instantSpace: Bool,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        let gen = beginActivation()

        if app.isHidden {
            app.unhide()
        }

        let wid = resolvedWindowID(cached: cachedWid) { PrivateAPI.cgWindowId(of: window) }
        if instantSpace && wid != 0 && switchSpaceThenActivate(windowID: wid, body: {
            guard isCurrentActivation(gen) else { return completion() }
            focusTab(app: app, window: window, tab: tab, wid: wid, isMinimized: isMinimized, generation: gen, completion: completion)
        }) {
            return
        }
        focusTab(app: app, window: window, tab: tab, wid: wid, isMinimized: isMinimized, generation: gen, completion: completion)
    }

    @MainActor
    private static func focusTab(
        app: NSRunningApplication,
        window: AXUIElement,
        tab: AXUIElement,
        wid: CGWindowID,
        isMinimized: Bool,
        generation gen: UInt64,
        completion: @escaping @MainActor @Sendable () -> Void
    ) {
        let pid = app.pid
        activateProcess(app)
        let apply: @Sendable () -> Void = {
            defer { DispatchQueue.main.async { completion() } }
            guard isCurrentActivation(gen) else { return }
            AXUIElementSetMessagingTimeout(window, 0.2)
            AXUIElementSetMessagingTimeout(tab, 0.2)
            if isMinimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            guard isCurrentActivation(gen) else { return }
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
            if wid != 0 {
                PrivateAPI.raiseWindow(pid: pid, wid: wid)
            }
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementSetAttributeValue(window, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard isCurrentActivation(gen) else { return }
            AXUIElementPerformAction(tab, kAXPressAction as CFString)
            AXUIElementSetAttributeValue(tab, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            movePointerToDisplayIfEnabled(of: wid, generation: gen)
        }
        if pid == getpid() { apply() } else { activationQueue.async(execute: apply) }
    }

    /// Opt-in (#205). Bounds come from the WindowServer, so a wedged app cannot stall this.
    static func movePointerToDisplayIfEnabled(of wid: CGWindowID, generation: UInt64) {
        guard wid != 0,
              isCurrentActivation(generation),
              UserDefaults.standard.bool(forKey: Preferences.Keys.movePointerAcrossDisplays),
              let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, wid) as? [NSDictionary],
              let boundsDict = info.first?[kCGWindowBounds as String] as? NSDictionary,
              let windowBounds = CGRect(dictionaryRepresentation: boundsDict),
              let pointer = CGEvent(source: nil)?.location else { return }
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &displays, &count)
        guard let target = ScreenSelection.pointerWarpTarget(
            windowBounds: windowBounds, pointer: pointer, displayBounds: displays.prefix(Int(count)).map(CGDisplayBounds)
        ) else { return }
        CGWarpMouseCursorPosition(target)
        // A warp freezes mouse input for ~0.25s; re-associating ends that at once.
        CGAssociateMouseAndMouseCursorPosition(1)
    }

    /// Landing a Space switch focuses that Space's frontmost app, which took focus
    /// from a raise sent before it (#188). Observe before posting the swipe so a
    /// fast transition cannot be missed; the timeout bounds a swipe the Dock dropped.
    @MainActor
    private static func switchSpaceThenActivate(
        windowID: CGWindowID,
        body: @escaping @MainActor @Sendable () -> Void
    ) -> Bool {
        let spaceLandingGraceNs: UInt64 = 100_000_000
        let spaceSwitchWatchdogNs: UInt64 = 500_000_000
        let center = NSWorkspace.shared.notificationCenter
        let pending = OSAllocatedUnfairLock(initialState: true)
        let targetSpace = PrivateAPI.space(forWindow: windowID)
        let sourceSpace = PrivateAPI.activeSpace()
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let runOnce: @MainActor @Sendable (String) -> Void = { result in
            guard pending.withLock({ isPending in
                defer { isPending = false }
                return isPending
            }) else { return }
#if DEBUG
            let elapsedMs = Double(DispatchTime.now().uptimeNanoseconds - startedAt) / 1_000_000
            let currentSpace = PrivateAPI.activeSpace().map { String($0) } ?? "unknown"
            let source = sourceSpace.map { String($0) } ?? "unknown"
            let target = targetSpace.map { String($0) } ?? "unknown"
            print(String(format: "[AppSwitch] phase=space-switch-wait result=%@ source=%@ target=%@ current=%@ elapsed=%.1f ms", result, source, target, currentSpace, elapsedMs))
#endif
            body()
        }
        let observer = center.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if let targetSpace, PrivateAPI.activeSpace() != targetSpace { return }
                runOnce("notification")
            }
        }

        guard PrivateAPI.switchToSpace(ofWindow: windowID) else {
            center.removeObserver(observer)
            return false
        }

        func pollForSpaceChange() {
            guard pending.withLock({ $0 }) else { return }
            let currentSpace = PrivateAPI.activeSpace()
            if let targetSpace, currentSpace == targetSpace {
                runOnce("space-id")
                return
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - startedAt
            if let sourceSpace, let currentSpace, currentSpace == sourceSpace, elapsed >= spaceLandingGraceNs {
                runOnce("no-space-change")
                return
            }
            guard elapsed < spaceSwitchWatchdogNs else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.01, execute: pollForSpaceChange)
        }
        pollForSpaceChange()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            center.removeObserver(observer)
            runOnce("timeout")
        }
        return true
    }

    @MainActor
    static func activateProcess(_ app: NSRunningApplication) {
#if DEBUG
        let startedAt = DispatchTime.now().uptimeNanoseconds
        let isAppSwitch = NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier
#endif

        guard #available(macOS 14.0, *) else {
            app.activate(options: [.activateIgnoringOtherApps])
#if DEBUG
            if isAppSwitch { logActivationTime(startedAt: startedAt, target: app, path: "legacy") }
#endif
            return
        }
        // activate(from:) is denied unless the active source yields first; a denied
        // request still lets the AX raise show the window, without key focus (#180).
        if NSApp.isActive {
            NSApp.yieldActivation(to: app)
            if app.activate(from: .current, options: []) {
#if DEBUG
                if isAppSwitch { logActivationTime(startedAt: startedAt, target: app, path: "coordinated") }
#endif
                return
            }
        }
        // Inactive source (primed commit, swipe) or a rejected coordinated request.
        _ = app.activate(options: [])
#if DEBUG
        if isAppSwitch { logActivationTime(startedAt: startedAt, target: app, path: "fallback") }
#endif
    }

#if DEBUG
    /// Log elapsed time from the activation request until macOS reports the target
    /// as frontmost.
    @MainActor
    private static func logActivationTime(startedAt: UInt64, target: NSRunningApplication, path: String) {
        let targetPid = target.processIdentifier
        let targetName = target.localizedName ?? target.bundleIdentifier ?? "pid:\(targetPid)"
        let deadline = startedAt + 5_000_000_000

        func report() {
            let now = DispatchTime.now().uptimeNanoseconds
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == targetPid {
                let milliseconds = Double(now - startedAt) / 1_000_000
                print(String(format: "[AppSwitch] phase=activation-request-to-frontmost path=%@ target=%@ elapsed=%.1f ms", path, targetName, milliseconds))
            } else if now >= deadline {
                print("[AppSwitch] phase=activation-request-to-frontmost path=\(path) target=\(targetName) frontmost timeout after 5000 ms")
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.001, execute: report)
            }
        }

        DispatchQueue.main.async(execute: report)
    }
#endif

    @MainActor
    private static func bringToFront(_ app: NSRunningApplication) {
        // A bundleless process (Minecraft's java) reports its executable as bundleURL,
        // and opening that runs it in Terminal (#204).
        if let bundleID = app.bundleIdentifier, let url = app.bundleURL {
            openActivating(url, bundleID: bundleID)
            return
        }
        activateProcess(app)
    }

    /// Launch-style activation is cooperative too on macOS 14+: without the yield the
    /// app opens behind whatever held focus (#180).
    @MainActor
    private static func openActivating(_ url: URL, bundleID: String?) {
        if #available(macOS 14.0, *), let bundleID {
            NSApp.yieldActivation(toApplicationWithBundleIdentifier: bundleID)
        }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }

    static func closeWindow(_ row: SwitcherRow) {
        guard let window = row.window, let pid = row.pid else { return }
        let isFullscreen = row.isFullscreen

        // Acting on our own window (the Settings window now appears in the
        // switcher): the AX press runs in-process and drives NSWindow /
        // window-management code, which must execute on the main thread —
        // running it off-main trips the main-thread checker and crashes the
        // whole app. `DispatchQueue.main` guarantees the real main thread;
        // a `Task { @MainActor }` would NOT, because the awaited
        // `nonisolated async` press hops back onto the generic executor
        // (SE-0338). Our own window's close button is available immediately,
        // so no retry is needed. Cross-process targets stay off-main.
        if pid == getpid() {
            DispatchQueue.main.async {
                Self.performCloseButtonPress(window: window)
            }
            return
        }

        // Resolve the ⌘W-fallback keycode HERE, on the caller's main thread.
        // `CloseKeycode.current()` reads the keyboard layout through Text Input
        // Source APIs (TISCopyCurrentKeyboardInputSource), which are main-thread
        // only — calling it from the detached task below trips the Main Thread
        // Checker and aborts the whole app (the exact crash seen when a window
        // with no usable AX close button fell through to the ⌘W path). Captured
        // into the task so the off-main close never touches TIS.
        let closeKeyCode = CloseKeycode.current()

        Task.detached(priority: .userInitiated) {
            if isFullscreen {
                AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                let wid = PrivateAPI.cgWindowId(of: window)
                if wid != 0 {
                    PrivateAPI.raiseWindow(pid: pid, wid: wid)
                }
                // Space transition typically ~400ms on Apple Silicon. 450ms
                // gives headroom without blocking a worker thread.
                try? await Task.sleep(nanoseconds: 450_000_000)
                postKeyShortcut(pid: pid, keyCode: closeKeyCode, axModifiers: 0) // ⌘W
                return
            }

            await pressCloseButton(window: window, pid: pid, attempts: 3, closeKeyCode: closeKeyCode)
        }
    }

    private static func pressCloseButton(window: AXUIElement, pid: pid_t, attempts: Int, closeKeyCode: CGKeyCode) async {
        for i in 0..<attempts {
            if performCloseButtonPress(window: window) { return }
            if i < attempts - 1 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        // Fallback for windows that don't expose an AX close button (System
        // Settings panes, the Accessibility permission window, some dialogs):
        // focus the window, then post ⌘W to the owning app.
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        let wid = PrivateAPI.cgWindowId(of: window)
        if wid != 0 {
            PrivateAPI.raiseWindow(pid: pid, wid: wid)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)
        postKeyShortcut(pid: pid, keyCode: closeKeyCode, axModifiers: 0) // ⌘W
    }

    /// Single synchronous attempt to press a window's AX close button. Returns
    /// true if the button was found and pressed. Safe to call on any thread for
    /// a cross-process window; for our OWN window the caller must be on the
    /// main thread (it drives NSWindow teardown in-process).
    @discardableResult
    private static func performCloseButtonPress(window: AXUIElement) -> Bool {
        var buttonValue: AnyObject?
        let err = AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &buttonValue)
        guard err == .success, CFGetTypeID(buttonValue as CFTypeRef) == AXUIElementGetTypeID() else {
            return false
        }
        return AXUIElementPerformAction(buttonValue as! AXUIElement, kAXPressAction as CFString) == .success
    }

    enum FullscreenMinimizeDecision: Equatable {
        case waitForExit
        case requestMinimize
        case complete
        case finalAttempt
    }

    /// Pure decision core for the asynchronous full-screen -> minimized
    /// transition. `AXFullScreen = false` only requests a Space transition; it
    /// does not guarantee that the window is ready to accept `AXMinimized` when
    /// the setter returns. Keep polling until full screen is observably off,
    /// then retry minimization until AX confirms it. A bounded final attempt
    /// prevents a broken target app from keeping the action alive forever.
    static func fullscreenMinimizeDecision(
        fullscreen: Bool?,
        minimized: Bool?,
        timedOut: Bool
    ) -> FullscreenMinimizeDecision {
        if minimized == true { return .complete }
        if timedOut { return .finalAttempt }
        if fullscreen == false { return .requestMinimize }
        return .waitForExit
    }

    private static let fullscreenMinimizePollInterval: TimeInterval = 0.05
    private static let fullscreenMinimizeTimeout: TimeInterval = 2.0

    /// Toggle a window's minimized state. `completion` always runs on the main
    /// actor after the final AX mutation (and, for a full-screen window, after
    /// AX confirms minimization or the bounded fallback fires). This lets the
    /// switcher refresh from completed state instead of racing a fixed timer.
    static func minimizeWindow(
        _ row: SwitcherRow,
        completion: @escaping @MainActor () -> Void = {}
    ) {
        guard let window = row.window, let app = row.app else {
            finishMinimize(completion)
            return
        }
        let wasMinimized = row.isMinimized
        let wasFullscreen = row.isFullscreen

        // In-process AX writes drive AppKit window-management code and must run
        // on the main thread. Cross-process AX stays off-main so a slow target
        // never stalls our UI. GCD is used for both paths so every poll remains
        // on the executor appropriate for that window.
        let queue = app.pid == getpid()
            ? DispatchQueue.main
            : DispatchQueue.global(qos: .userInitiated)
        queue.async {
            if wasMinimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                activateAndFinish(app, completion: completion)
                return
            }

            guard wasFullscreen else {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                finishMinimize(completion)
                return
            }

            let retryFullscreenExit = AXUIElementSetAttributeValue(
                window,
                "AXFullScreen" as CFString,
                kCFBooleanFalse
            ) != .success
            let deadline = DispatchTime.now() + fullscreenMinimizeTimeout
            scheduleFullscreenMinimizePoll(
                window: window,
                on: queue,
                deadline: deadline,
                retryFullscreenExit: retryFullscreenExit,
                completion: completion
            )
        }
    }

    private static func scheduleFullscreenMinimizePoll(
        window: AXUIElement,
        on queue: DispatchQueue,
        deadline: DispatchTime,
        retryFullscreenExit: Bool,
        completion: @escaping @MainActor () -> Void
    ) {
        queue.asyncAfter(deadline: .now() + fullscreenMinimizePollInterval) {
            let fullscreen = booleanAttribute("AXFullScreen" as CFString, of: window)
            let minimized = fullscreen == true
                ? nil
                : booleanAttribute(kAXMinimizedAttribute as CFString, of: window)
            let timedOut = DispatchTime.now().uptimeNanoseconds >= deadline.uptimeNanoseconds

            switch fullscreenMinimizeDecision(
                fullscreen: fullscreen,
                minimized: minimized,
                timedOut: timedOut
            ) {
            case .waitForExit:
                // Retry only when the initial setter was rejected. Once AX
                // accepts the request, polling observes the asynchronous Space
                // transition without repeatedly restarting the same mutation.
                let stillNeedsExitRetry = retryFullscreenExit
                    && AXUIElementSetAttributeValue(
                        window,
                        "AXFullScreen" as CFString,
                        kCFBooleanFalse
                    ) != .success
                scheduleFullscreenMinimizePoll(
                    window: window,
                    on: queue,
                    deadline: deadline,
                    retryFullscreenExit: stillNeedsExitRetry,
                    completion: completion
                )
            case .requestMinimize:
                _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                scheduleFullscreenMinimizePoll(
                    window: window,
                    on: queue,
                    deadline: deadline,
                    retryFullscreenExit: false,
                    completion: completion
                )
            case .complete:
                finishMinimize(completion)
            case .finalAttempt:
                Log.activator.warning("Timed out confirming full-screen minimization; applying one final AXMinimized request")
                if fullscreen != false {
                    _ = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
                }
                _ = AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                finishMinimize(completion)
            }
        }
    }

    private static func activateAndFinish(
        _ app: NSRunningApplication,
        completion: @escaping @MainActor () -> Void
    ) {
        DispatchQueue.main.async {
            activateProcess(app)
            completion()
        }
    }

    private static func finishMinimize(_ completion: @escaping @MainActor () -> Void) {
        DispatchQueue.main.async {
            completion()
        }
    }

    private static func postKeyShortcut(pid: pid_t, keyCode: CGKeyCode, axModifiers: Int) {
        let src = CGEventSource(stateID: .privateState)
        guard let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) else { return }

        var flags: CGEventFlags = []
        if (axModifiers & 8) == 0 { flags.insert(.maskCommand) }
        if (axModifiers & 1) != 0 { flags.insert(.maskShift) }
        if (axModifiers & 2) != 0 { flags.insert(.maskAlternate) }
        if (axModifiers & 4) != 0 { flags.insert(.maskControl) }

        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        up.postToPid(pid)
    }

    /// Zoom (green-button maximize) the row's window by pressing its AX zoom
    /// button. Apps without a zoom button (some dialogs/utilities) are no-ops.
    ///
    /// A full-screen window still exposes an `AXZoomButton` whose `AXPress`
    /// reports success and does nothing, so the hover dot looked dead on exactly
    /// the window the user wants to restore. Route that case through the
    /// `AXFullScreen` write instead, which does leave full screen.
    static func zoomWindow(_ row: SwitcherRow) {
        if row.isFullscreen { return toggleFullscreen(row) }
        guard let window = row.window, let app = row.app else { return }
        let apply: @Sendable () -> Void = {
            var buttonValue: AnyObject?
            let err = AXUIElementCopyAttributeValue(window, kAXZoomButtonAttribute as CFString, &buttonValue)
            guard err == .success, CFGetTypeID(buttonValue as CFTypeRef) == AXUIElementGetTypeID() else { return }
            AXUIElementPerformAction(buttonValue as! AXUIElement, kAXPressAction as CFString)
        }
        // Our own window must mutate on the main thread (window-management
        // constraint, same as close/minimize); other apps stay off-main.
        if app.pid == getpid() {
            DispatchQueue.main.async(execute: apply)
        } else {
            DispatchQueue.global(qos: .userInitiated).async(execute: apply)
        }
    }

    /// Toggle native (green-button) full screen on the row's window via the AX
    /// `AXFullScreen` attribute — the same attribute the window scan reads.
    /// Direction comes from `row.isFullscreen` (captured at scan time). Our own
    /// window mutates on the main thread (window-management constraint, same as
    /// close/minimize); other apps stay off-main so a slow cross-process AX write
    /// never blocks ours. No-op for rows without a window (placeholder /
    /// launchable) or apps that don't expose the attribute.
    static func toggleFullscreen(_ row: SwitcherRow) {
        guard let window = row.window, let app = row.app else { return }
        let shouldEnterFullscreen = !row.isFullscreen
        let apply: @Sendable () -> Void = {
            let target: CFBoolean = shouldEnterFullscreen ? kCFBooleanTrue : kCFBooleanFalse
            _ = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, target)
        }
        if app.pid == getpid() {
            DispatchQueue.main.async(execute: apply)
        } else {
            DispatchQueue.global(qos: .userInitiated).async(execute: apply)
        }
    }

    @MainActor
    static func hideApp(_ row: SwitcherRow) {
        guard let app = row.app else { return }
        if app.isHidden {
            app.unhide()
            activateProcess(app)
        } else {
            app.hide()
        }
    }

    /// Hide every regular (Dock-presence) app, clearing the screen to the desktop.
    /// A single, idempotent action — NOT a toggle. Apps the user added to "Keep
    /// apps visible" are skipped (read straight from `UserDefaults`; key mirrors
    /// `Preferences.Keys.hideAllExcludedBundleIDs`, so the two must stay in sync).
    ///
    /// Other apps are hidden with `.hide()`, background first (occluded — no flash,
    /// no focus change) then the frontmost last, so only one transition shows.
    ///
    /// Finder is handled differently. It can't be hidden with `.hide()`: macOS
    /// keeps one app active and falls back to Finder, so hiding it just makes the
    /// system re-promote (un-hide) it — that read as a toggle and left its window
    /// on screen. Instead we MINIMIZE Finder's windows via Accessibility (already
    /// granted), clearing them from the desktop while Finder stays the active
    /// desktop owner — no toggle. Skipped when the user excluded Finder.
    /// `showAllApps()` un-minimizes them again.
    static func hideAllApps() {
        let excluded = Set(UserDefaults.standard.stringArray(forKey: "Switcher.hideAllExcludedBundleIDs") ?? [])
        let selfPid = getpid()
        let frontApp = NSWorkspace.shared.frontmostApplication
        let frontPid = frontApp?.pid
        // Remember the hide-time frontmost app so `showAllApps()` can raise it back
        // on top (the window the user hid everything from). Skip self; otherwise
        // record it even if it's in the keep-visible set — it stays the app the
        // user wants to return to. Require a bundleID (real user apps always have
        // one): it lets the show-side pid match confirm identity, so a recycled pid
        // belonging to a different process can't be raised by mistake. Always
        // assign (value or nil) so a stale entry from a previous hide can't be reused.
        if let frontApp, frontApp.activationPolicy == .regular,
           frontApp.pid != selfPid,
           let bid = frontApp.bundleIdentifier {
            lastHideFrontmost.withLock { $0 = (frontApp.pid, bid) }
        } else {
            lastHideFrontmost.withLock { $0 = nil }
        }
        let running = NSWorkspace.shared.runningApplications
        let targets = running.filter { app in
            app.activationPolicy == .regular
                && app.pid != selfPid
                && app.bundleIdentifier != finderBundleID
                && !app.isHidden
                && !(app.bundleIdentifier.map(excluded.contains) ?? false)
        }
        // frontmost hidden last (its hide is the only visible transition).
        for app in targets.sorted(by: { ($1.pid == frontPid ? 1 : 0) > ($0.pid == frontPid ? 1 : 0) }) {
            app.hide()
        }
        if !excluded.contains(finderBundleID),
           let finderPid = running.first(where: { $0.bundleIdentifier == finderBundleID })?.pid {
            DispatchQueue.global(qos: .userInitiated).async {
                let minimized = minimizeFinderWindows(pid: finderPid)
                // Union, not assign: a second hide-all before any show-all only
                // reports the windows opened since the first one.
                finderWindowsMinimizedByHideAll.withLock { $0.formUnion(minimized) }
            }
        }
    }

    /// Unhide every regular app currently hidden (by `hideAllApps()` or a manual
    /// ⌘H) and un-minimize Finder's windows (the counterpart to hideAllApps()'s
    /// Finder minimize). Raises the app that was frontmost when `hideAllApps()`
    /// last ran *last*, so the window the user hid everything from returns on top.
    /// When there's no remembered hide-time app (show-all without a prior shortcut
    /// hide, or after a relaunch), it activates nothing — the apps just reappear
    /// and focus stays put, the old stateless behavior.
    @MainActor
    static func showAllApps() {
        let running = NSWorkspace.shared.runningApplications
        let runningIDs = running.map {
            (pid: $0.pid, bundleID: $0.bundleIdentifier, terminated: $0.isTerminated)
        }
        let remembered = lastHideFrontmost.withLock { value -> (pid: pid_t, bundleID: String?)? in
            defer { value = nil }
            return value
        }
        let targetPid = showAllRaisePid(remembered: remembered, running: runningIDs)
        let raiseTarget = targetPid.flatMap { pid in running.first { $0.pid == pid } }
        // Unhide everything except the raise target first, so the target's
        // activation below is the final, on-top transition (no focus thrash).
        for app in running
        where app.activationPolicy == .regular && app.isHidden && app.pid != targetPid {
            app.unhide()
        }
        // Restore only what hide-all minimized, and consume the record so a later
        // show-all can't re-open a window the user has since put away themselves.
        let ourMinimized = finderWindowsMinimizedByHideAll.withLock { ids -> Set<CGWindowID> in
            defer { ids = [] }
            return ids
        }
        if !ourMinimized.isEmpty,
           let finderPid = running.first(where: { $0.bundleIdentifier == finderBundleID })?.pid {
            DispatchQueue.global(qos: .userInitiated).async {
                restoreFinderWindows(pid: finderPid, ids: ourMinimized)
            }
        }
        // Raise the hide-time source app last so it ends frontmost. Unhide it first
        // if it was hidden. activateProcess() is the same app-level raise the rest
        // of the file uses.
        if let raiseTarget {
            if raiseTarget.isHidden { raiseTarget.unhide() }
            activateProcess(raiseTarget)
        }
    }

    /// The Finder windows `hideAllApps()` minimized, so `showAllApps()` restores
    /// exactly those. Finder can't be `.hide()`'d, so hide-all minimizes instead —
    /// but minimizing is not the transient state hiding is, so the reversal has to
    /// be just as precise: un-minimizing *every* Finder window would silently undo
    /// a window the user had put away themselves, long before any hide-all.
    private static let finderWindowsMinimizedByHideAll =
        OSAllocatedUnfairLock<Set<CGWindowID>>(initialState: [])

    /// Minimize every currently un-minimized Finder window, answering the ids of
    /// the ones actually touched (used for Finder, which can't be `.hide()`'d —
    /// see `hideAllApps()`). Cross-process AX, so call off-main; a short messaging
    /// timeout keeps a wedged Finder from stalling.
    private static func minimizeFinderWindows(pid: pid_t) -> Set<CGWindowID> {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var windowsValue: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement] else { return [] }
        var touched: Set<CGWindowID> = []
        for window in windows {
            var minimizedValue: AnyObject?
            if AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &minimizedValue) == .success,
               (minimizedValue as? Bool) == true { continue }   // already away, not ours to restore
            // Resolve the id *before* minimizing: right after the state flips the
            // window can report id 0 for a few hundred ms. A window we cannot
            // identify is left alone rather than minimized with no way back.
            let id = PrivateAPI.cgWindowId(of: window)
            guard id != 0,
                  AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanTrue) == .success
            else { continue }
            touched.insert(id)
        }
        return touched
    }

    /// Un-minimize exactly the Finder windows `ids` names. Same off-main / timeout
    /// contract as `minimizeFinderWindows`.
    private static func restoreFinderWindows(pid: pid_t, ids: Set<CGWindowID>) {
        guard !ids.isEmpty else { return }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var windowsValue: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue) == .success,
              let windows = windowsValue as? [AXUIElement] else { return }
        for window in windows where ids.contains(PrivateAPI.cgWindowId(of: window)) {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    static func quitApp(_ row: SwitcherRow) {
        guard let app = row.app else { return }
        if app.bundleIdentifier == finderBundleID {
            return
        }
        app.terminate()
    }

    /// SIGKILL the row's app. Use when the AppleEvent that `terminate()` sends
    /// is being ignored (hung event loop, runaway script). Finder is guarded
    /// like `quitApp` — killing it would log the user out via launchd respawn
    /// loops on some setups.
    static func forceQuitApp(_ row: SwitcherRow) {
        guard let app = row.app else { return }
        if app.bundleIdentifier == finderBundleID {
            return
        }
        let pid = app.pid
        guard pid > 0 else { return }
        kill(pid, SIGKILL)
    }

    // MARK: - Move window between displays / Spaces

    /// Resolve the focused window of the system's frontmost app. The switcher
    /// panel is a non-activating `NSPanel`, so this still returns the user's
    /// real window while the switcher is open — window-management chords act on
    /// the *current* window, not the highlighted switcher row.
    /// Nil if there's no frontmost app, it's us, or it has no focused window.
    static func frontmostFocusedWindow() -> AXUIElement? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return focusedWindow(pid: app.pid)
    }

    /// Focused window of `pid` via AX. A short messaging timeout keeps a wedged
    /// app from stalling the caller. Safe to call off the main thread: the AX
    /// request is serviced in the target process and only the (thread-safe)
    /// AXUIElement crosses back — so the switcher can resolve it during the
    /// primed phase without blocking the reveal critical path. Nil for self, an
    /// invalid pid, or no focused window.
    static func focusedWindow(pid: pid_t) -> AXUIElement? {
        guard pid > 0, pid != getpid() else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.25)
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let windowValue = focused,
              CFGetTypeID(windowValue) == AXUIElementGetTypeID() else { return nil }
        return (windowValue as! AXUIElement)
    }

    /// The window's bounds in **Accessibility coordinates** (top-left origin of
    /// the primary display, y-down) read synchronously via the AX API. Returns
    /// nil if the attributes are missing/typed wrong. Call OFF the main thread —
    /// `AXUIElementCopyAttributeValue` can block up to the messaging timeout on a
    /// busy app. The caller converts to Cocoa coordinates and picks a screen.
    ///
    /// `timeout` is pinned on `window` for the read and released after it (0 =
    /// back to the global default). Both halves belong here rather than at the
    /// call site: the timeout is per element *instance*, so the value set on an
    /// application element is NOT inherited by the windows it hands back and an
    /// unpinned read falls back to the multi-second system default — and these
    /// elements outlive the read, so a cap left behind would silently apply to
    /// every later AX call on that window.
    static func axBounds(of window: AXUIElement, timeout: Float) -> CGRect? {
        AXUIElementSetMessagingTimeout(window, timeout)
        defer { AXUIElementSetMessagingTimeout(window, 0) }
        var posRef: AnyObject?
        var sizeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let pos = posRef, let size = sizeRef else { return nil }
        return WindowEnumerator.frameFromAttributes(pos, size)
    }

    /// Bounds of the frontmost on-screen window of `pid`, for apps that expose no
    /// focused window (`kAXFocusedWindow` missing: Finder showing only the desktop,
    /// or an app with thin AX support). Backs `.activeWindow` panel placement,
    /// whose only question is *which display the app is on*.
    ///
    /// Asked of the **WindowServer**, not of the app: one
    /// `CGWindowListCopyWindowInfo` call — the same list enumeration already reads
    /// (`WindowEnumerator.snapshotCGWindowMap`) — instead of up to 14 AX
    /// round-trips to a process that, by the time we get here, has already timed
    /// out once on `focusedWindow(pid:)`. A wedged app cannot stall it, so the
    /// wall-clock budget the AX scan needed goes away with it, and the list is
    /// front-to-back, which makes "front" a real ordering rather than
    /// `kAXWindows`' arbitrary one.
    ///
    /// `.optionOnScreenOnly` is the filter placement wants: it drops minimized and
    /// other-Space windows by construction — a window the user cannot see says
    /// nothing about which display they are working on. `cgWindowBucket` still
    /// runs on what remains, so this agrees with what the switcher considers a
    /// real window rather than placing the panel by a Dock-level overlay or an
    /// invisible helper surface. Its size gate is left in Stage Manager-unaware
    /// mode deliberately: the ~83×103 strip tiles it drops (#116) sit on the same
    /// display as the stage they belong to, so dropping them cannot change which
    /// display this returns — and the frontmost app's own window, being on stage,
    /// is reported at full size and ahead of them.
    /// Bounds come back in the same top-left global space as AX, so callers convert
    /// them identically. Nil when the app has no on-screen window.
    static func frontWindowBounds(pid: pid_t) -> CGRect? {
        // `[NSDictionary]`, not `[[String: Any]]`: the entries stay toll-free
        // bridged, so only the four keys read below are bridged (same reason
        // `snapshotCGWindowMap` does it).
        guard pid > 0, pid != getpid(),
              let entries = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                       kCGNullWindowID) as? [NSDictionary] else { return nil }
        for entry in entries {
            guard (entry[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
                  let rect = CGRect(dictionaryRepresentation: boundsDict), !rect.isEmpty,
                  WindowEnumerator.cgWindowBucket(
                      layer: (entry[kCGWindowLayer as String] as? Int) ?? 0,
                      alpha: (entry[kCGWindowAlpha as String] as? Double) ?? 1,
                      width: rect.width, height: rect.height) == .normal else { continue }
            return rect
        }
        return nil
    }

    /// Per-request timeout for `scanPlacement(of:)` — the one AX read the
    /// placement capture makes on the frontmost app's own window.
    ///
    /// It bounds how long a *wedged* app can occupy the background thread, which
    /// is precisely the app that reaches placement (`focusedWindow(pid:)` timed
    /// out for it too). What matters is the whole chain, not this read alone:
    /// worst case a capture costs `focusedWindow`'s 0.25s, plus this 0.05s, plus
    /// `frontWindowBounds` — which asks the WindowServer and so cannot be stalled
    /// by the app — for ~0.3s total, inside `adoptLateTargetScreen`'s 0.6s window.
    /// Keep that sum under the window when tuning either end: past it a wedged app
    /// is *guaranteed* to lose the mode rather than merely risking it.
    ///
    /// The timeout is per `AXUIElement`, not per process. The value set on the
    /// application element is NOT inherited by the window elements it hands back,
    /// so the window reads re-pin it. Without that a single read falls back to the
    /// multi-second system default.
    private static let axScanTimeout: Float = 0.05

    private static let placementAttributes = [
        kAXTitleAttribute, kAXMinimizedAttribute, kAXPositionAttribute, kAXSizeAttribute,
    ] as CFArray

    /// The window's title and its bounds for placement, in ONE AX round-trip.
    ///
    /// The reveal worker wants both, and the window scan already reads this exact
    /// set through `AXUIElementCopyMultipleAttributeValues` for the same reason:
    /// the work is bound by cross-process AX IPC latency, not CPU, so collapsing
    /// reads into one round-trip is the largest latency win available here
    /// (`WindowEnumerator`, measured ~70% faster end-to-end). Four sequential
    /// reads become one, and the worst case a wedged app can impose drops from
    /// four messaging timeouts to one. With options 0 a missing attribute comes
    /// back as an error placeholder, which the casts treat as absent — same
    /// fallback as separate reads.
    ///
    /// `bounds` is nil for windows that cannot place a panel — minimized, or
    /// zero-sized. A minimized window keeps reporting its pre-minimize AX
    /// position, so taking its bounds opens the switcher on a display where the
    /// app shows nothing. An empty rect is rejected for the mirror-image reason:
    /// an app mid-launch (or one restoring a window) can report a zero-sized
    /// focused window, `screen(forAXBounds:)` resolves a zero-area rect to no
    /// screen at all, and adopting it would short-circuit a fallback that would
    /// have placed the panel correctly. Both rejections live here rather than at
    /// the call sites because every caller wants the same answer — and the one
    /// call site that forgot the emptiness check placed the panel by cursor
    /// instead, silently. The title is returned either way: it is the window's
    /// identity, not its placement.
    ///
    /// Call OFF the main thread. The pin is per element *instance* and is released
    /// on the way out (0 = use the global timeout), because one of the elements
    /// passed here is the switcher's retained `openFocusedWindow`: leaving a 50 ms
    /// cap on it would silently apply to every later AX write a window-management
    /// chord makes to that same window.
    static func scanPlacement(of window: AXUIElement) -> (title: String, bounds: CGRect?) {
        AXUIElementSetMessagingTimeout(window, axScanTimeout)
        defer { AXUIElementSetMessagingTimeout(window, 0) }
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(window, placementAttributes,
                                                     AXCopyMultipleAttributeOptions(rawValue: 0),
                                                     &valuesRef) == .success,
              let values = valuesRef as? [AnyObject], values.count == 4 else { return ("", nil) }
        let title = (values[0] as? String) ?? ""
        guard (values[1] as? Bool) != true,
              let bounds = WindowEnumerator.frameFromAttributes(values[2], values[3]),
              !bounds.isEmpty else { return (title, nil) }
        return (title, bounds)
    }

    /// AX title of `window`, pinned for `timeout` and released, exactly like
    /// `scanPlacement(of:)` and for the same reason: the timeout set on the
    /// application element is not inherited, so an unpinned title read falls back
    /// to the multi-second system default. The budget is the caller's because the
    /// only caller left is a background MRU refresh, whose tolerance for a slow
    /// app is nothing like the reveal path's. Call OFF the main thread; "" when
    /// the app has no title to give.
    static func scanTitle(of window: AXUIElement, timeout: Float) -> String {
        AXUIElementSetMessagingTimeout(window, timeout)
        defer { AXUIElementSetMessagingTimeout(window, 0) }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &value) == .success
        else { return "" }
        return value as? String ?? ""
    }

    /// Arrange an explicit window on its current screen. Used by the switcher
    /// for the window it captured at open time (see `openFocusedWindow`).
    /// Always on main: `applyArrangement` reads `NSScreen.screens` (documented
    /// main-thread only — off-main access throws `NSInternalInconsistencyException`
    /// on macOS Tahoe) and the MainActor cycle/pref state. The AX writes are cheap.
    static func arrange(window: AXUIElement, _ arrangement: WindowArrangement) {
        DispatchQueue.main.async {
            Self.applyArrangement(window: window, arrangement: arrangement)
        }
    }

    /// Move an explicit window to the adjacent display in `direction`. On main for
    /// the same `NSScreen.screens` main-thread reason as `arrange(window:)`.
    static func moveToDisplay(window: AXUIElement, direction: MoveDirection) {
        DispatchQueue.main.async {
            Self.repositionToAdjacentDisplay(window: window, direction: direction)
        }
    }

    /// Arrange the frontmost app's focused window on its current screen. Backs
    /// the global window-management hotkeys (#7) when the switcher is closed —
    /// here a live `frontmostApplication` read is correct because no panel is up.
    static func arrangeFrontmostWindow(_ arrangement: WindowArrangement) {
        guard let window = frontmostFocusedWindow() else { return }
        arrange(window: window, arrangement)
    }

    /// Move the frontmost app's focused window to the adjacent display. Global
    /// (switcher-closed) counterpart of `moveToDisplay(window:direction:)`.
    static func moveFrontmostWindowToDisplay(direction: MoveDirection) {
        guard let window = frontmostFocusedWindow() else { return }
        moveToDisplay(window: window, direction: direction)
    }

    /// Restore an explicit window to the frame snapshotted before its last
    /// arrange/move (see `PreviousFrameStore`). No-op if nothing was saved for it.
    /// On main for the same `NSScreen.screens` reason as `arrange(window:)`.
    static func restoreFrame(window: AXUIElement) {
        DispatchQueue.main.async {
            Self.applyRestore(window: window)
        }
    }

    /// Restore the frontmost app's focused window. Global (switcher-closed)
    /// counterpart of `restoreFrame(window:)`.
    static func restoreFrontmostWindowFrame() {
        guard let window = frontmostFocusedWindow() else { return }
        restoreFrame(window: window)
    }

    private static func applyArrangement(window: AXUIElement, arrangement: WindowArrangement) {
        guard !NSScreen.screens.isEmpty else { return }
        // Cap AX messaging: this runs on the main thread and makes several AX
        // reads/writes, each of which would otherwise block up to the 6 s global
        // default on a wedged target app. The timeout is per-element-instance —
        // the cap set in `focusedWindow` applied to the app element only.
        AXUIElementSetMessagingTimeout(window, 0.25)
        // Anchor the AX↔Cocoa flip to the origin-zero "Main display": NSScreen
        // .screens order is not guaranteed primary-first, so picking screens[0]
        // would flip against the wrong height when displays are reordered. (The
        // empty case is already excluded by the guard above.)
        let mainHeight = (NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.screens[0]).frame.maxY

        var posRef: AnyObject?
        var sizeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              CFGetTypeID(posRef as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef as CFTypeRef) == AXValueGetTypeID() else { return }
        var axPos = CGPoint.zero
        var axSize = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &axPos)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &axSize)

        let cocoaRect = CGRect(
            x: axPos.x,
            y: mainHeight - axPos.y - axSize.height,
            width: axSize.width,
            height: axSize.height
        )
        guard let screen = screenContaining(rect: cocoaRect) else { return }
        // Snapshot the pre-arrange frame so ⌃⌘⌫ can restore it (see
        // `PreviousFrameStore` / `restoreFrame`). Captured here — after we know an
        // arrange will actually run — keyed by the window's CGWindowID.
        let preArrangeId = PrivateAPI.cgWindowId(of: window)
        let wasFullscreen = isFullscreen(window: window)
        MainActor.assumeIsolated {
            PreviousFrameStore.save(windowId: preArrangeId, cocoaRect: cocoaRect, wasFullscreen: wasFullscreen)
        }
        let v = screen.visibleFrame
        // Left/right halves width-cycle (½→⅔→⅓) on repeated presses when the
        // user enabled it; every other arrangement always uses its fixed frame.
        // `applyArrangement` only runs inside `DispatchQueue.main.async`, so the
        // MainActor reads (pref + cycle state) are safe via `assumeIsolated`. The
        // cycle is tracked by window id, not re-derived from the resulting frame,
        // so it advances even on apps that don't honor an exact size write.
        let target: CGRect
        if let side = arrangement.cyclingSide,
           MainActor.assumeIsolated({ Preferences.shared.cycleTileWidths }) {
            let wid = preArrangeId
            let fraction = MainActor.assumeIsolated { TileCycler.nextFraction(windowId: wid, side: side) }
            target = WindowArrangement.tileFrame(side: side, fraction: fraction, visibleFrame: v)
        } else {
            // A non-cycling arrangement (top/bottom half / corner / maximize / center) breaks the
            // tile cycle, so the next tile-left/right restarts at ½ rather than
            // resuming a stale index.
            MainActor.assumeIsolated { TileCycler.reset() }
            target = WindowArrangement.frame(for: arrangement, visibleFrame: v, windowSize: axSize)
        }

        // Order: size first, then position. Some apps clamp position against the
        // *old* size; setting size first lets the position land correctly.
        var newSize = CGSize(width: target.width, height: target.height)
        if let sizeValue = AXValueCreate(.cgSize, &newSize) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        }
        var newAXPos = CGPoint(x: target.minX, y: mainHeight - (target.minY + target.height))
        if let posValue = AXValueCreate(.cgPoint, &newAXPos) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
        }
        // Re-assert size after the move: an app that resisted the first resize
        // (min-size constraints relative to the old origin) often accepts it now.
        if let sizeValue = AXValueCreate(.cgSize, &newSize) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        }
    }

    private static func repositionToAdjacentDisplay(window: AXUIElement, direction: MoveDirection) {
        guard !NSScreen.screens.isEmpty else { return }
        // Same main-thread AX messaging cap as `applyArrangement`.
        AXUIElementSetMessagingTimeout(window, 0.25)
        // AX coordinates are top-left origin (y down) anchored at the main screen;
        // Cocoa screen frames are bottom-left origin. `mainHeight` bridges them.
        // Anchor the AX↔Cocoa flip to the origin-zero "Main display": NSScreen
        // .screens order is not guaranteed primary-first, so picking screens[0]
        // would flip against the wrong height when displays are reordered. (The
        // empty case is already excluded by the guard above.)
        let mainHeight = (NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.screens[0]).frame.maxY

        var posRef: AnyObject?
        var sizeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              CFGetTypeID(posRef as CFTypeRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef as CFTypeRef) == AXValueGetTypeID() else { return }
        var axPos = CGPoint.zero
        var axSize = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &axPos)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &axSize)

        let cocoaRect = CGRect(
            x: axPos.x,
            y: mainHeight - axPos.y - axSize.height,
            width: axSize.width,
            height: axSize.height
        )
        guard let current = screenContaining(rect: cocoaRect),
              let target = adjacentScreen(to: current, direction: direction) else { return }

        // Snapshot the pre-move frame so ⌃⌘⌫ can return the window to the display
        // it came from (see `PreviousFrameStore`).
        let preMoveId = PrivateAPI.cgWindowId(of: window)
        let wasFullscreen = isFullscreen(window: window)
        MainActor.assumeIsolated {
            PreviousFrameStore.save(windowId: preMoveId, cocoaRect: cocoaRect, wasFullscreen: wasFullscreen)
        }

        let cv = current.visibleFrame
        let tv = target.visibleFrame
        let relX = cv.width > 0 ? (cocoaRect.minX - cv.minX) / cv.width : 0
        let relY = cv.height > 0 ? (cocoaRect.minY - cv.minY) / cv.height : 0
        var newX = tv.minX + relX * tv.width
        var newY = tv.minY + relY * tv.height
        // Clamp so the window stays on-screen (no resize).
        newX = min(max(newX, tv.minX), max(tv.minX, tv.maxX - axSize.width))
        newY = min(max(newY, tv.minY), max(tv.minY, tv.maxY - axSize.height))

        var newAXPos = CGPoint(x: newX, y: mainHeight - (newY + axSize.height))
        guard let value = AXValueCreate(.cgPoint, &newAXPos) else { return }
        AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, value)
    }

    private static func booleanAttribute(_ attribute: CFString, of window: AXUIElement) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, attribute, &ref) == .success else { return nil }
        return ref as? Bool
    }

    /// Read a window's native full-screen state. Best-effort: any AX failure or a
    /// window that doesn't expose `AXFullScreen` reads as not-full-screen.
    private static func isFullscreen(window: AXUIElement) -> Bool {
        booleanAttribute("AXFullScreen" as CFString, of: window) ?? false
    }

    /// Put `window` back to its `PreviousFrameStore` snapshot. Re-enters full
    /// screen if it was full-screen before; otherwise exits full screen (if it's
    /// in it now) and writes the saved position + size. Same size-first ordering
    /// and Cocoa↔AX flip as `applyArrangement`.
    private static func applyRestore(window: AXUIElement) {
        guard !NSScreen.screens.isEmpty else { return }
        // Same main-thread AX messaging cap as `applyArrangement` (also covers
        // the `isFullscreen` reads below — the cap rides the element instance).
        AXUIElementSetMessagingTimeout(window, 0.25)
        let wid = PrivateAPI.cgWindowId(of: window)
        guard let saved = MainActor.assumeIsolated({ PreviousFrameStore.saved(for: wid) }) else { return }

        if saved.wasFullscreen {
            if !isFullscreen(window: window) {
                _ = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanTrue)
            }
            return
        }
        // A full-screen window ignores frame writes — drop out of it first. The
        // exit animates, so the position/size below is best-effort on that frame;
        // the common restore (un-maximize, un-tile) isn't full-screen and lands
        // immediately.
        if isFullscreen(window: window) {
            _ = AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, kCFBooleanFalse)
        }

        // Anchor the AX↔Cocoa flip to the origin-zero "Main display": NSScreen
        // .screens order is not guaranteed primary-first, so picking screens[0]
        // would flip against the wrong height when displays are reordered. (The
        // empty case is already excluded by the guard above.)
        let mainHeight = (NSScreen.screens.first(where: { $0.frame.origin == .zero })
            ?? NSScreen.screens[0]).frame.maxY
        let target = saved.cocoaRect
        var newSize = CGSize(width: target.width, height: target.height)
        if let sizeValue = AXValueCreate(.cgSize, &newSize) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        }
        var newAXPos = CGPoint(x: target.minX, y: mainHeight - (target.minY + target.height))
        if let posValue = AXValueCreate(.cgPoint, &newAXPos) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, posValue)
        }
        // Re-assert size (apps that clamped against the old origin often accept it
        // now), mirroring `applyArrangement`.
        if let sizeValue = AXValueCreate(.cgSize, &newSize) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sizeValue)
        }
    }

    private static func screenContaining(rect: CGRect) -> NSScreen? {
        NSScreen.screens.max { a, b in
            intersectionArea(a.frame, rect) < intersectionArea(b.frame, rect)
        }
    }

    private static func intersectionArea(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let i = a.intersection(b)
        guard !i.isNull else { return 0 }
        return max(0, i.width) * max(0, i.height)
    }

    private static func adjacentScreen(to current: NSScreen, direction: MoveDirection) -> NSScreen? {
        let c = CGPoint(x: current.frame.midX, y: current.frame.midY)
        let candidates = NSScreen.screens.filter { $0 != current }.filter { s in
            let p = CGPoint(x: s.frame.midX, y: s.frame.midY)
            switch direction {
            case .left: return p.x < c.x
            case .right: return p.x > c.x
            case .up: return p.y > c.y     // Cocoa y increases upward
            case .down: return p.y < c.y
            }
        }
        return candidates.min { a, b in
            let pa = CGPoint(x: a.frame.midX, y: a.frame.midY)
            let pb = CGPoint(x: b.frame.midX, y: b.frame.midY)
            switch direction {
            case .left, .right: return abs(pa.x - c.x) < abs(pb.x - c.x)
            case .up, .down: return abs(pa.y - c.y) < abs(pb.y - c.y)
            }
        }
    }
}
