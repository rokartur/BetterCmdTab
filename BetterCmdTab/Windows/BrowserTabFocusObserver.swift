import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics

/// Always-on AX observation of running browsers' active-tab changes, feeding
/// `BrowserTabMRUTracker` so the browser-tab-MRU mode can return ⌘Tab to the
/// previously used *tab*, not just the previous window (#39).
///
/// A browser tab switch makes the window's AX title flip to the new active tab,
/// but `AppCatalogCache` deliberately DROPS `kAXTitleChangedNotification` while the
/// panel is hidden (title churn is the loudest notification) — so tab switches the
/// user makes between ⌘Tab presses are invisible to it. This observer fills that
/// gap, but ONLY for browser apps and ONLY while the pref is on, so the cost is
/// strictly opt-in. It reads the focused window's AX title (a cheap attribute) on
/// each change — never Apple Events — and bumps the tracker.
///
/// One `AXObserver` per running browser, created off-main (the AX add can block on
/// a slow app) and its run-loop source installed on main. Lifecycle follows
/// NSWorkspace launch/terminate.
@MainActor
final class BrowserTabFocusObserver {
    // Async AX reads can briefly outlive the controller during teardown. A weak
    // link turns a late result into a no-op instead of dereferencing an unowned
    // tracker that has already been released.
    private weak var tracker: BrowserTabMRUTracker?
    private var observers: [pid_t: AXObserver] = [:]
    /// pids whose observer is being built off-main, so a second launch/scan can't
    /// double-create before the first install lands.
    private var building: [pid_t: UInt64] = [:]
    private var nextBuildToken: UInt64 = 0
    /// pids with a focused-window read in flight, coalescing a burst of title
    /// notifications for one app into a single off-main AX read.
    private var inFlight: [pid_t: UInt64] = [:]
    private var nextReadToken: UInt64 = 0
    private var launchObs: NSObjectProtocol?
    private var termObs: NSObjectProtocol?
    private var enabled = false

    nonisolated private static let notifications: [String] = [
        kAXTitleChangedNotification as String,
        kAXFocusedWindowChangedNotification as String,
        kAXMainWindowChangedNotification as String,
    ]

    init(tracker: BrowserTabMRUTracker) { self.tracker = tracker }

    nonisolated deinit {
        tearDownOnMainActor {
            if enabled { stop() }
        }
    }

    /// Turn observation on/off. Idempotent. Off tears down every observer and the
    /// workspace hooks, so a disabled feature costs nothing.
    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        if on { start() } else { stop() }
    }

    private func start() {
        let nc = NSWorkspace.shared.notificationCenter
        launchObs = nc.addObserver(forName: NSWorkspace.didLaunchApplicationNotification,
                                   object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            MainActor.assumeIsolated { self?.addObserver(for: app) }
        }
        termObs = nc.addObserver(forName: NSWorkspace.didTerminateApplicationNotification,
                                 object: nil, queue: .main) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            let pid = app.pid
            MainActor.assumeIsolated {
                self?.removeObserver(pid: pid)
                // The window's tabs are gone with the app — but we don't know its
                // wids here; the tracker's cap + dead-key harmlessness covers it.
            }
        }
        for app in NSWorkspace.shared.runningApplications { addObserver(for: app) }
        // Seed the current tab so the FIRST ⌘Tab after enabling/launch already has
        // it as most-recent (row 0), before any focus change is observed — otherwise
        // an as-yet-unseen current tab sinks to the back and the first step lands
        // wrong until the tracker warms.
        seedFrontmost()
    }

    /// Bump the frontmost browser's active tab to MRU front, once, on enable.
    private func seedFrontmost() {
        guard enabled,
              let front = NSWorkspace.shared.frontmostApplication,
              front.pid != getpid(),
              BrowserTabs.Family.from(bundleID: front.bundleIdentifier) != nil else { return }
        handleChange(pid: front.pid)
    }

    private func stop() {
        let nc = NSWorkspace.shared.notificationCenter
        if let o = launchObs { nc.removeObserver(o); launchObs = nil }
        if let o = termObs { nc.removeObserver(o); termObs = nil }
        for pid in Array(observers.keys) { removeObserver(pid: pid) }
        observers.removeAll()
        building.removeAll()
        inFlight.removeAll()
    }

    private func addObserver(for app: NSRunningApplication) {
        let pid = app.pid
        guard enabled,
              observers[pid] == nil, building[pid] == nil,
              pid != getpid(),
              BrowserTabs.Family.from(bundleID: app.bundleIdentifier) != nil else { return }
        nextBuildToken &+= 1
        let buildToken = nextBuildToken
        building[pid] = buildToken
        // Encode the refcon as a bit-pattern integer so it crosses the queue
        // boundary as a Sendable value (mirrors AppCatalogCache).
        let refconBits = UInt(bitPattern: Unmanaged.passUnretained(self).toOpaque())
        DispatchQueue.global(qos: .utility).async {
            guard let refcon = UnsafeMutableRawPointer(bitPattern: refconBits) else { return }
            let observer = Self.buildObserver(pid: pid, refcon: refcon)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                // A terminate/relaunch or disable/re-enable can supersede this
                // blocked build. Do not clear the newer build's slot or attach
                // an observer created for the old process.
                guard self.building[pid] == buildToken else { return }
                self.building.removeValue(forKey: pid)
                guard self.enabled, self.observers[pid] == nil, let observer else { return }
                guard let live = NSRunningApplication(processIdentifier: pid),
                      !live.isTerminated,
                      BrowserTabs.Family.from(bundleID: live.bundleIdentifier) != nil else { return }
                CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
                self.observers[pid] = observer
            }
        }
    }

    private func removeObserver(pid: pid_t) {
        building.removeValue(forKey: pid)
        inFlight.removeValue(forKey: pid)
        guard let observer = observers.removeValue(forKey: pid) else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
    }

    /// Off-main AX work: create the observer and register the notifications. The
    /// returned observer isn't bound to a run loop yet — the caller installs the
    /// source on main. Mirrors `AppCatalogCache.buildAXObserver`.
    nonisolated private static func buildObserver(pid: pid_t, refcon: UnsafeMutableRawPointer) -> AXObserver? {
        var observer: AXObserver?
        let cb: AXObserverCallback = { _, element, _, refcon in
            guard let refcon else { return }
            let me = Unmanaged<BrowserTabFocusObserver>.fromOpaque(refcon).takeUnretainedValue()
            var pid: pid_t = 0
            AXUIElementGetPid(element, &pid)
            // The callback fires on the main run loop (the source is added there).
            MainActor.assumeIsolated { me.handleChange(pid: pid) }
        }
        guard AXObserverCreate(pid, cb, &observer) == .success, let observer else { return nil }
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, 0.2)
        for name in notifications { _ = AXObserverAddNotification(observer, axApp, name as CFString, refcon) }
        return observer
    }

    /// A browser fired a title/focus change — resolve its focused window's active
    /// tab off-main and bump it to MRU front. Coalesced per pid.
    private func handleChange(pid: pid_t) {
        guard enabled, inFlight[pid] == nil else { return }
        nextReadToken &+= 1
        let readToken = nextReadToken
        inFlight[pid] = readToken
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let info = Self.focusedWindowInfo(pid: pid)
            DispatchQueue.main.async {
                guard let self else { return }
                // Do not let a stale read clear a newer post-reenable request.
                guard self.inFlight[pid] == readToken else { return }
                self.inFlight.removeValue(forKey: pid)
                guard self.enabled, let info, info.wid != 0,
                      !info.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                self.tracker?.bump(BrowserTabMRUTracker.tabKey(wid: info.wid, title: info.title))
            }
        }
    }

    /// Budget for both AX reads in `focusedWindowInfo`, bounded because they run
    /// on every browser focus and title change, but not at a hair trigger:
    /// nothing waits on the result, and a read that times out does not degrade —
    /// it drops the MRU bump entirely, since `handleChange` has no tab key to
    /// build without a title. At 0.05 a browser busy loading a heavy page could
    /// lose bumps on the focused-window read alone. 0.25 matches
    /// `Activator.focusedWindow` and still bounds the stall this function's own
    /// doc promises to bound; the read runs on `.utility`, coalesced per pid, so
    /// nothing on the reveal path waits on it.
    private nonisolated static let axTimeout: Float = 0.25

    /// The pid's focused window's CGWindowID, its AX title (its active tab's title
    /// for a browser) and whether it is a standard window. `nonisolated` so it
    /// runs off the main thread — the AX reads can stall for the messaging
    /// timeout on an unresponsive app.
    nonisolated static func focusedWindowInfo(pid: pid_t) -> (wid: CGWindowID, title: String, isStandard: Bool)? {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, Self.axTimeout)
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &focused) == .success,
              let focusedVal = focused,
              CFGetTypeID(focusedVal) == AXUIElementGetTypeID() else { return nil }
        let window = focusedVal as! AXUIElement
        let wid = PrivateAPI.cgWindowId(of: window)
        // The timeout pinned above is on the app element and is NOT inherited by
        // the window it handed back, so this read carries its own — otherwise it
        // falls back to the multi-second system default.
        AXUIElementSetMessagingTimeout(window, Self.axTimeout)
        // Title and subrole in one round-trip: a title change, the loudest
        // notification, pays nothing for the subrole only a focus change uses.
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(window, [kAXTitleAttribute, kAXSubroleAttribute] as CFArray,
                                                     AXCopyMultipleAttributeOptions(rawValue: 0),
                                                     &valuesRef) == .success,
              let values = valuesRef as? [AnyObject], values.count == 2 else { return (wid, "", false) }
        return (wid, values[0] as? String ?? "", values[1] as? String == kAXStandardWindowSubrole as String)
    }
}
