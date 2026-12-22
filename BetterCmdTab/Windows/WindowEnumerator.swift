import AppKit
import ApplicationServices
import CoreGraphics
import os

struct WindowInfo {
    let ref: AXUIElement
    /// WindowServer id of this window, resolved once during the scan. The stable
    /// identity across AX element churn — used for z-order ranking, MRU, and
    /// matching a window across refreshes without re-querying `_AXUIElementGetWindow`.
    let cgWindowID: CGWindowID
    let title: String
    let isMinimized: Bool
    let isFullscreen: Bool
    let windowSize: CGSize?
    /// In-content `AXTabs` children of this window (the deep tab strip some apps
    /// expose, e.g. via an `AXTabGroup`). Empty for the common case — most apps,
    /// including Finder/Terminal/TextEdit, do NOT expose this. Native window
    /// tabs are represented by `tabWindows` instead.
    let tabs: [AXUIElement]
    /// Native macOS window-tab siblings, when this is the collapsed front tab of
    /// a group (Finder/Terminal/TextEdit/Ghostty/…). Each entry is a real
    /// NSWindow (own title + CGWindowID) at the same on-screen frame; raising
    /// one selects that tab. Includes this window itself, in tab order. Empty
    /// for an ordinary single window and whenever "expand tabs as windows" is on
    /// (each tab is then its own `WindowInfo`).
    let tabWindows: [TabWindowRef]
    /// True when this window is a background tab of a native tab group kept as
    /// its own row ("expand tabs as windows"). A tabbed-away window is ordered
    /// out and belongs to no Space, which is also the phantom-window signal —
    /// this flag exempts it from that filter so expand mode keeps its rows.
    let isTabSibling: Bool

    init(
        ref: AXUIElement,
        cgWindowID: CGWindowID = 0,
        title: String,
        isMinimized: Bool,
        isFullscreen: Bool = false,
        tabs: [AXUIElement] = [],
        tabWindows: [TabWindowRef] = [],
        isTabSibling: Bool = false,
        windowSize: CGSize? = nil
    ) {
        self.ref = ref
        self.cgWindowID = cgWindowID
        self.title = title
        self.isMinimized = isMinimized
        self.isFullscreen = isFullscreen
        self.windowSize = windowSize
        self.tabs = tabs
        self.tabWindows = tabWindows
        self.isTabSibling = isTabSibling
    }
}

/// One window in a native macOS window-tab group. Each tab is a distinct
/// NSWindow — own AX element, title, and CGWindowID — sharing the group's
/// on-screen frame; AX exposes only the front tab, the others are recovered by
/// the brute-force scan. Raising a tab's window selects that tab.
struct TabWindowRef {
    let ref: AXUIElement
    let title: String
    let cgWindowID: CGWindowID
}

/// Hashable wrapper around `AXUIElement` whose equality follows the CF identity
/// contract (`CFEqual`), not raw pointer or `CFHash` integer comparison. Use
/// this as a dictionary key when the value semantically belongs to a specific
/// AX element — CFHash alone is non-unique across distinct elements and would
/// silently collide.
struct AXRef: Hashable {
    let element: AXUIElement
    static func == (lhs: AXRef, rhs: AXRef) -> Bool { CFEqual(lhs.element, rhs.element) }
    func hash(into hasher: inout Hasher) { hasher.combine(CFHash(element)) }
}

/// Per-pid window inventory captured from `CGWindowListCopyWindowInfo`.
/// `ids` is the membership set used to confirm AX scan coverage; `zOrder`
/// holds each pid's on-screen windows front to back so we can
/// surface windows in the switcher in the same order the user sees them
/// stacked on screen instead of whatever arbitrary order AX returns.
struct CGWindowSnapshot {
    let ids: [pid_t: Set<CGWindowID>]
    let zOrder: [pid_t: [CGWindowID]]
    /// Wids WindowServer reports at a non-switchable window level — Dock level
    /// (20) and above (menus, status items, pop-ups, overlays, HUDs, notification
    /// panels, screensaver) plus the sub-normal desktop band (< 0). Dropped during
    /// enumeration so they never become switcher rows even though AX lists them as
    /// standard windows. Floating/modal/utility windows (levels 1–19) are NOT here
    /// — they are legitimate user windows and stay in the switcher.
    let nonNormalLayer: [pid_t: Set<CGWindowID>]
    /// Wids WindowServer reports as currently ordered in (`kCGWindowIsOnscreen`).
    /// A tabbed-away native-tab window is ordered out while its front tab is
    /// ordered in — the discriminator the tab-stack resolver uses on macOS
    /// builds where AppKit lists background tabs in `kAXWindowsAttribute`.
    let onscreen: [pid_t: Set<CGWindowID>]

    static let empty = CGWindowSnapshot(ids: [:], zOrder: [:], nonNormalLayer: [:], onscreen: [:])

    func ids(for pid: pid_t) -> Set<CGWindowID> { ids[pid] ?? [] }
    func zOrder(for pid: pid_t) -> [CGWindowID] { zOrder[pid] ?? [] }
    func nonNormalLayer(for pid: pid_t) -> Set<CGWindowID> { nonNormalLayer[pid] ?? [] }
    func onscreen(for pid: pid_t) -> Set<CGWindowID> { onscreen[pid] ?? [] }
}

enum WindowEnumerator {
    /// Waterfox can allocate a window token around 1518 (#354). Allow
    /// sparse, higher ids while keeping the same deadline for dense AX trees.
    static let bruteForceIDs: Range<UInt64> = 0..<4096
    /// Wall-clock cap on the brute-force scan. Guards the case where the CG hint
    /// contains a window id the AX API can never resolve to an element (layer-0
    /// composited overlays etc.): the `isSubset` early-exit can then never fire,
    /// so without this bound the loop probes every id — each up to a 0.025s
    /// AX IPC, seconds of a pinned core, on every refresh/bump for that pid.
    /// Time is the honest bound because only *resolvable* ids cost an IPC: an
    /// unused id returns nil instantly, so a sparse id space is cheap to sweep
    /// in full.
    /// An id-gap budget cut those sparse-but-valid windows off instead.
    private static let bruteForceTimeBudget: TimeInterval = 0.25
    private static let preFilterTimeout: Float = 0.025
    private static let confirmedTimeout: Float = 0.2

    /// Lowest CGWindow level we treat as a non-switchable overlay: Dock level
    /// (20). Windows at this level and above are system surfaces (Dock, menus,
    /// status items, pop-ups, overlays, HUDs, notification panels, screensaver);
    /// levels 1–19 (floating "keep on top", modal panel, utility) are legitimate
    /// user windows kept in the switcher.
    static let dockWindowLevel = Int(CGWindowLevelForKey(.dockWindow))
    static let junkSurfaceSide: CGFloat = 100

    private static let windowManagerDefaults = UserDefaults(suiteName: "com.apple.WindowManager")

    /// Whether Stage Manager is on. It reports every *off-stage* window to
    /// WindowServer at its shrunken strip-tile geometry (~83×103, ordered out)
    /// while the Accessibility API keeps reporting the window's real frame — so
    /// two WindowServer-derived heuristics stop holding while it is on (#116):
    ///
    ///   1. the sub-100px "junk surface" gate in `cgWindowBucket` would drop
    ///      every off-stage window out of the CG hint, starving the brute-force
    ///      AX scan (and making the hint reject anything it did find), and
    ///   2. "ordered out, next to an ordered-in front" stops meaning "native
    ///      background tab" — Stage Manager orders windows out *en masse*, so
    ///      `resolveTabStacks`' near-frame rule folds real cascaded windows away.
    ///
    /// `GloballyEnabled` in `com.apple.WindowManager` is the system toggle; the
    /// key is absent until Stage Manager is first enabled, which reads as false.
    /// The suite is cached (one CFPrefs lookup per read) and picks up changes
    /// made while we run, so toggling Stage Manager takes effect on the next scan.
    static var isStageManagerEnabled: Bool {
        windowManagerDefaults?.bool(forKey: "GloballyEnabled") ?? false
    }

    /// Classification of a `CGWindowListCopyWindowInfo` entry for snapshot
    /// bucketing. `.normal` windows feed the id/z-order hint; `.nonNormalLayer`
    /// windows (Dock-level-and-above overlays plus the sub-normal desktop band)
    /// are recorded so enumeration can drop them; `.excluded` covers invisible or
    /// sub-100px surfaces ignored entirely. Layer takes precedence: a
    /// non-switchable-layer window is `.nonNormalLayer` even if also tiny/transparent.
    enum CGWindowBucket: Equatable {
        case normal
        case nonNormalLayer
        case excluded
    }

    static func cgWindowBucket(layer: Int, alpha: Double, width: Double, height: Double, stageManager: Bool = false) -> CGWindowBucket {
        // Drop only non-switchable surfaces: Dock level (20) and above, plus the
        // sub-normal desktop band (< 0). Levels 1–19 — floating ("keep on top"),
        // modal panels, utility windows — are real user windows and stay. The
        // Teams notification phantom sits at level 20 (Dock), so it's still caught.
        if layer >= Self.dockWindowLevel || layer < 0 { return .nonNormalLayer }
        if alpha <= 0 { return .excluded }
        // The size gate assumes anything this small is a helper surface, which is
        // false under Stage Manager: it reports every off-stage window at its
        // ~83×103 strip-tile size, so the gate would exclude real user windows
        // from the CG hint and the on-screen set (#116).
        if !stageManager, width < Self.junkSurfaceSide || height < Self.junkSurfaceSide { return .excluded }
        return .normal
    }

    /// Snapshot of every window grouped by owner pid via the public
    /// `CGWindowListCopyWindowInfo` API. Uses `.optionAll` (not
    /// `.optionOnScreenOnly`) so fullscreen windows living on their own
    /// Spaces are included — they're invisible from the current Space and
    /// would otherwise drop out of the hint set, causing the brute scan to
    /// miss them entirely.
    ///
    /// The z-order comes from a second, `.optionOnScreenOnly` list, the only one
    /// WindowServer documents as front to back: `.optionAll` keeps creation
    /// order through raises (measured on macOS 27.2). Callers sort their AX
    /// results by it, so windows list in the order the user sees them stacked.
    static func snapshotCGWindowMap() -> CGWindowSnapshot {
        // Cast to `[NSDictionary]`, not `[[String: Any]]`: the entries stay
        // toll-free-bridged CFDictionaries (no per-window Swift dictionary
        // allocated, no eager bridge of the ~10 keys we never read). Only the
        // 6 fields below get bridged, on access. This runs on the cold-reveal
        // full-scan path and on every coalesced bump, so the saved allocations
        // add up.
        guard let all = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary],
              let onscreenFrontToBack = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [NSDictionary] else {
            return .empty
        }
        // Read once for the whole snapshot, not per window.
        return snapshot(all: all, onscreenFrontToBack: onscreenFrontToBack, stageManager: isStageManagerEnabled)
    }

    /// Pure core of `snapshotCGWindowMap`, split out so the z-order source is testable.
    static func snapshot(all: [NSDictionary], onscreenFrontToBack: [NSDictionary], stageManager: Bool) -> CGWindowSnapshot {
        var ids: [pid_t: Set<CGWindowID>] = [:]
        var nonNormalLayer: [pid_t: Set<CGWindowID>] = [:]
        var onscreen: [pid_t: Set<CGWindowID>] = [:]
        for entry in all {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t else { continue }
            guard let widNum = entry[kCGWindowNumber as String] as? Int else { continue }
            let wid = CGWindowID(widNum)
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            // Missing bounds key => treat as large enough, preserving the prior
            // "no bounds -> keep" behavior. A present-but-empty bounds dict yields
            // 0 and is correctly excluded by the size gate inside cgWindowBucket.
            var width = Double.greatestFiniteMagnitude
            var height = Double.greatestFiniteMagnitude
            if let bounds = entry[kCGWindowBounds as String] as? NSDictionary {
                width = (bounds["Width"] as? Double) ?? 0
                height = (bounds["Height"] as? Double) ?? 0
            }
            switch cgWindowBucket(layer: layer, alpha: alpha, width: width, height: height, stageManager: stageManager) {
            case .normal:
                ids[ownerPID, default: []].insert(wid)
                if (entry[kCGWindowIsOnscreen as String] as? Bool) == true {
                    onscreen[ownerPID, default: []].insert(wid)
                }
            case .nonNormalLayer:
                nonNormalLayer[ownerPID, default: []].insert(wid)
            case .excluded:
                break
            }
        }
        // Off-screen windows (minimized, hidden, on another Space) stay unranked,
        // so `sortedByZOrder` keeps them behind the on-screen ones in AX order.
        var zOrder: [pid_t: [CGWindowID]] = [:]
        for entry in onscreenFrontToBack {
            guard let ownerPID = entry[kCGWindowOwnerPID as String] as? pid_t,
                  let widNum = entry[kCGWindowNumber as String] as? Int,
                  ids[ownerPID]?.contains(CGWindowID(widNum)) == true else { continue }
            zOrder[ownerPID, default: []].append(CGWindowID(widNum))
        }
        return CGWindowSnapshot(ids: ids, zOrder: zOrder, nonNormalLayer: nonNormalLayer, onscreen: onscreen)
    }

    /// Back-compat entry point for the cold full-catalog paths (`AppCatalog`,
    /// `AppCatalogCache.computeEntries`) that don't carry a per-pid coverage
    /// memo. Discards the uncoverable-wid set `enumerate` returns. The hot
    /// incremental path (`AppCatalogCache.bumpApps`) calls `enumerate` directly
    /// to thread the memo that suppresses the repeat brute scan.
    static func windows(
        forPid pid: pid_t,
        isRegularApp: Bool = true,
        expectedCGWindowIDs: Set<CGWindowID> = [],
        cgZOrder: [CGWindowID] = [],
        nonNormalLayerWids: Set<CGWindowID> = [],
        onscreenWids: Set<CGWindowID> = []
    ) -> [WindowInfo] {
        enumerate(
            forPid: pid,
            isRegularApp: isRegularApp,
            expectedCGWindowIDs: expectedCGWindowIDs,
            cgZOrder: cgZOrder,
            nonNormalLayerWids: nonNormalLayerWids,
            onscreenWids: onscreenWids
        ).windows
    }

    /// Whether the brute-force AX token scan is worth running. True only for a
    /// regular app whose CG hint still has a *coverable* window the AX
    /// windows-list pass missed: wids already proven AX-unresolvable
    /// (`knownUncoverable`, memoized by a prior full sweep) are subtracted
    /// first, so a permanently-unresolvable surface (HUD/NSPanel/sheet sized
    /// like a window) can no longer force a fresh sweep on every refresh.
    /// Pure — the testable decision seam. Empty hint ⇒ false (nothing to find).
    static func needsBruteScan(
        isRegularApp: Bool,
        expectedCGWindowIDs: Set<CGWindowID>,
        coveredWids: Set<CGWindowID>,
        knownUncoverable: Set<CGWindowID>
    ) -> Bool {
        guard isRegularApp else { return false }
        return !expectedCGWindowIDs.subtracting(knownUncoverable).isSubset(of: coveredWids)
    }

    /// CG-hint wids a full sweep could not resolve to an accepted AX window —
    /// the set memoized so the next refresh skips re-discovering the same gap.
    /// Self-pruning: a wid that leaves the CG hint (surface closed) or that AX
    /// later does resolve simply drops out next time this is recomputed.
    static func uncoverableWids(
        expectedCGWindowIDs: Set<CGWindowID>,
        coveredWids: Set<CGWindowID>
    ) -> Set<CGWindowID> {
        expectedCGWindowIDs.subtracting(coveredWids)
    }

    // AX can omit other-Space windows whose token is beyond the bounded sweep (#346).
    // Only reuse a reference while both WindowServer and AX still identify the same window.
    static func canRecover(_ wid: CGWindowID, expected: Set<CGWindowID>, covered: Set<CGWindowID>,
                           liveID: @autoclosure () -> CGWindowID) -> Bool {
        wid != 0 && expected.contains(wid) && !covered.contains(wid) && liveID() == wid
    }

    /// The windows of the last scan that WindowServer still lists. Stands in for the
    /// AX answer while the app is too busy to give one: its windows are open and on
    /// screen, and an empty scan would turn it into a "no window" row at the end.
    static func windowsKeptWhileBusy(_ previous: [WindowInfo], expected: Set<CGWindowID>) -> [WindowInfo] {
        previous.filter { expected.contains($0.cgWindowID) }
    }

    /// Full per-pid window enumeration. Returns the windows plus the
    /// `uncoverableWids` the caller should memoize (keyed on this same
    /// `expectedCGWindowIDs`) to short-circuit `needsBruteScan` next time.
    /// `isBusy` is true when the app has windows but let an AX read time out, so
    /// the result is stale or partial and the caller should scan again.
    static func enumerate(
        forPid pid: pid_t,
        isRegularApp: Bool = true,
        expectedCGWindowIDs: Set<CGWindowID> = [],
        cgZOrder: [CGWindowID] = [],
        knownUncoverable: Set<CGWindowID> = [],
        nonNormalLayerWids: Set<CGWindowID> = [],
        onscreenWids: Set<CGWindowID> = [],
        previous: [WindowInfo] = []
    ) -> (windows: [WindowInfo], uncoverable: Set<CGWindowID>, isBusy: Bool) {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, Self.confirmedTimeout)

        var elements: [AXUIElement] = []
        var seenByElement = Set<AXRef>()
        var seenByWid = Set<CGWindowID>()
        // Remember each accepted element's WindowServer id so the build pass can
        // stamp `WindowInfo.cgWindowID` without a second `_AXUIElementGetWindow`.
        var widByElement: [AXRef: CGWindowID] = [:]

        func appendIfNew(_ e: AXUIElement, verifiedID: CGWindowID? = nil) {
            let ref = AXRef(element: e)
            if seenByElement.contains(ref) { return }
            let wid = verifiedID ?? PrivateAPI.cgWindowId(of: e)
            // Drop AX elements without a WindowServer id. Two cases produce
            // this and neither belongs in the switcher: (1) a window mid-
            // destruction — after `kAXCloseAction` / pressing the close
            // button, `kAXWindowsAttribute` still lists the dying element
            // for ~100–300ms while `_AXUIElementGetWindow` already returns 0.
            // Letting these through caused the just-closed row to flash back
            // on the next cache refresh. (2) Pre-registered windows that have
            // not yet been promoted to a real CG window — also not user-
            // actionable. The brute-force scan already enforced this; the
            // AX-windows-list path silently didn't, which is the asymmetry
            // that allowed the flicker. Keep both paths consistent.
            guard wid != 0 else { return }
            // Drop windows WindowServer reports at a non-normal window level
            // (notification panels/HUDs/overlays). These are AX-listed as
            // standard windows but are not user-switchable — e.g. the Teams
            // Notification Center helper's off-screen "Window" at layer 20.
            if nonNormalLayerWids.contains(wid) { return }
            if seenByWid.contains(wid) { return }
            seenByWid.insert(wid)
            seenByElement.insert(ref)
            widByElement[ref] = wid
            elements.append(e)
        }

        var windowsValue: AnyObject?
        let listResult = AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsValue)
        // No CG window means nothing to wait for (a process without an AX server
        // gives the same error on every read).
        var isBusy = listResult == .cannotComplete && !expectedCGWindowIDs.isEmpty
        if isBusy {
            let kept = windowsKeptWhileBusy(previous, expected: expectedCGWindowIDs)
            if !kept.isEmpty { return (sortedByZOrder(kept, cgZOrder: cgZOrder), [], true) }
        }
        if listResult == .success, let axWindows = windowsValue as? [AXUIElement] {
            for w in axWindows { appendIfNew(w) }
        }

        // Snapshot which elements the app's own window list exposed, before the
        // brute scan runs. This is the discriminator for native window tabs:
        // AppKit lists only the FRONT tab of a group, so any window the brute
        // scan recovers at the same frame as an AX-listed window is a background
        // tab — never a genuinely separate window (two real overlapping windows
        // are both in the AX list). Drives collapse/expand below.
        let axListRefs = seenByElement

        // Re-read attributes and run normal tab grouping below, just like a token hit.
        for window in previous where canRecover(window.cgWindowID, expected: expectedCGWindowIDs,
                                               covered: seenByWid, liveID: PrivateAPI.cgWindowId(of: window.ref)) {
            appendIfNew(window.ref, verifiedID: window.cgWindowID)
        }

        // Skip brute-force AX scan when the CG window list says AX already has
        // every on-screen window covered. Apps with no CG-AX gap (the common
        // case) pay zero brute-scan cost.
        // An empty CG hint means WindowServer reported no qualifying on-screen
        // windows for this pid (the snapshot uses `.optionAll`, so fullscreen and
        // other-Space windows are already covered). The brute-force token scan
        // would only rediscover windows that have a CGWindowID, so there is
        // nothing for it to find — skip it.
        let needBruteScan = needsBruteScan(
            isRegularApp: isRegularApp,
            expectedCGWindowIDs: expectedCGWindowIDs,
            coveredWids: seenByWid,
            knownUncoverable: knownUncoverable
        )

        if needBruteScan {
            let acceptedSubroles: Set<String> = [
                kAXStandardWindowSubrole as String,
                kAXDialogSubrole as String,
            ]
            let deadline = ProcessInfo.processInfo.systemUptime + bruteForceTimeBudget
            for axId in bruteForceIDs {
                // Wasted-work bound: an unresolvable CG id keeps `isSubset` from
                // ever completing, so cap the sweep by the time it actually costs.
                if ProcessInfo.processInfo.systemUptime > deadline {
                    Log.switcher.debug("brute AX scan: stopping at id \(axId) for pid \(pid) — \(bruteForceTimeBudget)s budget spent (\(seenByWid.count) found, CG hint not fully covered)")
                    break
                }
                guard let e = PrivateAPI.axElement(pid: pid, axId: axId) else { continue }
                AXUIElementSetMessagingTimeout(e, Self.preFilterTimeout)

                var elemPid: pid_t = 0
                guard AXUIElementGetPid(e, &elemPid) == .success, elemPid == pid else { continue }

                var roleValue: AnyObject?
                AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &roleValue)
                guard (roleValue as? String) == (kAXWindowRole as String) else { continue }

                AXUIElementSetMessagingTimeout(e, Self.confirmedTimeout)

                var subroleValue: AnyObject?
                AXUIElementCopyAttributeValue(e, kAXSubroleAttribute as CFString, &subroleValue)
                guard let subrole = subroleValue as? String, acceptedSubroles.contains(subrole) else { continue }

                let wid = PrivateAPI.cgWindowId(of: e)
                guard wid != 0 else { continue }

                if !expectedCGWindowIDs.isEmpty {
                    // CG hint mode: only accept windows the CG list confirmed.
                    if !expectedCGWindowIDs.contains(wid) { continue }
                } else {
                    // Legacy size filter when no CG hint available.
                    var sizeValue: AnyObject?
                    AXUIElementCopyAttributeValue(e, kAXSizeAttribute as CFString, &sizeValue)
                    if let sv = sizeValue, CFGetTypeID(sv) == AXValueGetTypeID() {
                        var size = CGSize.zero
                        AXValueGetValue(sv as! AXValue, .cgSize, &size)
                        if size.width < Self.junkSurfaceSide || size.height < Self.junkSurfaceSide { continue }
                    } else {
                        continue
                    }
                }

                appendIfNew(e)
                // Coverage can change only here. Avoid set subtraction on
                // every unused token in a sparse AX tree.
                if !needsBruteScan(
                    isRegularApp: isRegularApp,
                    expectedCGWindowIDs: expectedCGWindowIDs,
                    coveredWids: seenByWid,
                    knownUncoverable: knownUncoverable
                ) { break }
            }
        }

        var infos: [WindowInfo] = []
        infos.reserveCapacity(elements.count)

        let acceptedSubroles: Set<String> = [
            kAXStandardWindowSubrole as String,
            kAXDialogSubrole as String,
        ]
        // Fetch the per-window attributes in a single AX round-trip rather
        // than one per attribute. The scan is bound by cross-process AX IPC
        // latency, not CPU, so collapsing them to 1 per window is the largest
        // reveal-latency win here (measured ~70% faster end-to-end, byte-
        // identical results vs the per-attribute reads). With options 0 a
        // missing attribute comes back as an AXValue error placeholder, which
        // the `as?` casts treat as absent — same fallback as before.
        let attrNames = [
            kAXSubroleAttribute,
            kAXTabsAttribute,
            kAXMinimizedAttribute,
            "AXFullScreen" as CFString,
            kAXTitleAttribute,
            kAXPositionAttribute,
            kAXSizeAttribute,
        ] as CFArray
        // Per-window attributes, one batched AX IPC per window (blank titles
        // and small untitled dialogs pay extra reads). We materialize them up
        // front because the merged-window dedup below needs to know which
        // frames belong to a native tab group *before* deciding what to drop,
        // and that fact can come from any window in the list regardless of
        // iteration order.
        struct RawWindow {
            let element: AXUIElement
            let cgWindowID: CGWindowID
            let tabs: [AXUIElement]
            let minimized: Bool
            let fullscreen: Bool
            let title: String
            let frame: CGRect?
            let windowSize: CGSize?
            let fromAXList: Bool
        }
        var raws: [RawWindow] = []
        raws.reserveCapacity(elements.count)
        // Windows whose own attribute read timed out, carried over from `previous`.
        var kept: [WindowInfo] = []
        let isOwnProcess = pid == getpid()
        for window in elements {
            AXUIElementSetMessagingTimeout(window, Self.confirmedTimeout)
            var valuesRef: CFArray?
            let result = AXUIElementCopyMultipleAttributeValues(window, attrNames, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef)
            if result == .cannotComplete, let wid = widByElement[AXRef(element: window)] {
                isBusy = true
                kept += windowsKeptWhileBusy(previous, expected: expectedCGWindowIDs.intersection([wid]))
                continue
            }
            guard result == .success,
                  let values = valuesRef as? [AnyObject], values.count == 7 else { continue }

            let subrole = (values[0] as? String) ?? ""
            guard acceptedSubroles.contains(subrole) else { continue }

            let tabs = (values[1] as? [AXUIElement]) ?? []
            let minimized = (values[2] as? Bool) ?? false
            let fullscreen = (values[3] as? Bool) ?? false
            var windowTitle = (values[4] as? String) ?? ""
            let size = sizeFromAttribute(values[6])
            // TextInputUI lists its cursor indicator as an untitled AXDialog beside the real window.
            // AXSize is the real size even when Stage Manager gives WindowServer strip-tile bounds.
            if !isOwnProcess, isSmallUntitledDialog(subrole: subrole, title: windowTitle, size: size),
               isChromelessDialog(window) {
                Log.switcher.debug("dropped chromeless dialog wid \(widByElement[AXRef(element: window)] ?? 0) for pid \(pid)")
                continue
            }
            // Walking our own AX tree off main re-enters the layout engine (see `isOwnProcess` in SwitcherController).
            if windowTitle.isEmpty, !isOwnProcess {
                windowTitle = contentTitle(of: window, timeout: Self.confirmedTimeout)
            }
            if isQuillProxy(title: windowTitle, bundleID: NSRunningApplication(processIdentifier: pid)?.bundleIdentifier) {
                continue
            }
            // Minimized windows legitimately share (0, 0), so they never group.
            // Fullscreen windows keep their frame: `resolveTabStacks` never folds
            // one (two fullscreen windows share the display frame, issue #10) but
            // lets it anchor its spaceless background tabs (#301).
            let frame = minimized ? nil : frameFromAttributes(values[5], size: size)

            raws.append(RawWindow(
                element: window,
                cgWindowID: widByElement[AXRef(element: window)] ?? 0,
                tabs: tabs,
                minimized: minimized,
                fullscreen: fullscreen,
                title: windowTitle,
                frame: frame,
                windowSize: size,
                fromAXList: axListRefs.contains(AXRef(element: window))
            ))
        }

        // Native macOS window tabs: each tab is its own NSWindow at the group's
        // shared frame. On current macOS AppKit exposes only the FRONT tab in
        // the app's window list — the background tabs surface only via the
        // brute scan, so a brute-only window at an AX-listed window's exact
        // frame is a background tab (two real overlapping windows are both
        // AX-listed — issue #10 stays safe). Shapes that rule misses (issue
        // #81) — a background tab left at its stale pre-merge frame
        // (CotEditor), or AX-listed on macOS builds that list every tab window
        // (Sonoma) — are caught by the near-frame rule: ordered out near a front
        // (ordered in and AX-listed, or on a Space when the app is hidden or on
        // another Space, #301) and reported spaceless. Ordered-in windows and
        // windows that resolve to a Space are never folded (#148).
        // Collapse keeps the front tab and attaches the rest as `tabWindows`
        // for the `\` peek; expand emits one row per tab. No reliance on
        // `AXTabs` (which these apps don't expose).
        let expand = UserDefaults.standard.bool(forKey: Preferences.Keys.expandTabsAsWindows)
        let frames = raws.map(\.frame)
        let fromAXList = raws.map(\.fromAXList)
        let onscreen = raws.map { onscreenWids.contains($0.cgWindowID) }
        let fullscreen = raws.map(\.fullscreen)
        // Space membership is one WindowServer IPC per window, so resolve it
        // only for the windows the near-frame tab rule can act on. Empty for
        // apps without a tab-shaped group — the common case pays nothing.
        var spaceless = [Bool](repeating: false, count: raws.count)
        var onSpace = [Bool](repeating: false, count: raws.count)
        // Under Stage Manager the near-frame rule is off (see `isStageManagerEnabled`),
        // so skip the per-window Space IPCs that only feed it.
        let stageManager = isStageManagerEnabled
        let spaceQueryIndices = stageManager
            ? []
            : tabSpaceQueryIndices(frames: frames, fromAXList: fromAXList, onscreen: onscreen, fullscreen: fullscreen)
        if !spaceQueryIndices.isEmpty {
            let membership = PrivateAPI.spaceMembership(forWindows: spaceQueryIndices.map { raws[$0].cgWindowID })
            for i in spaceQueryIndices {
                spaceless[i] = membership.spaceless.contains(raws[i].cgWindowID)
                onSpace[i] = membership.resolved[raws[i].cgWindowID] != nil
            }
        }
        let resolution = resolveTabStacks(
            frames: frames,
            fromAXList: fromAXList,
            onscreen: onscreen,
            fullscreen: fullscreen,
            spaceless: spaceless,
            onSpace: onSpace,
            expand: expand,
            stageManager: stageManager
        )
        for (i, raw) in raws.enumerated() where resolution.keep[i] {
            let siblings = resolution.siblingIndices[i] ?? []
            let tabRefs: [TabWindowRef] = siblings.isEmpty ? [] : ([i] + siblings).map { idx in
                TabWindowRef(ref: raws[idx].element, title: raws[idx].title, cgWindowID: raws[idx].cgWindowID)
            }
            // Ordered by the front window's tab bar, so the `\` strip lists the
            // tabs left to right as the app draws them rather than front-first.
            // Never for our own windows: walking our AX tree off the main thread
            // re-enters the layout engine (see `isOwnProcess` in SwitcherController).
            let tabWindows = isOwnProcess ? tabRefs : orderedTabWindows(front: raw.element, windows: tabRefs)
            infos.append(WindowInfo(
                ref: raw.element,
                cgWindowID: raw.cgWindowID,
                title: raw.title,
                isMinimized: raw.minimized,
                isFullscreen: raw.fullscreen,
                tabs: raw.tabs.count > 1 ? raw.tabs : [],
                tabWindows: tabWindows,
                isTabSibling: resolution.tabSibling[i],
                windowSize: raw.windowSize
            ))
        }

        // Wids the CG hint listed but no accepted AX window covered — memoize so
        // the next refresh with the same hint skips the brute sweep entirely. A
        // busy app proves nothing about its windows, so nothing is memoized then.
        let uncoverable = isBusy ? [] : uncoverableWids(expectedCGWindowIDs: expectedCGWindowIDs, coveredWids: seenByWid)
        return (sortedByZOrder(infos + kept, cgZOrder: cgZOrder), uncoverable, isBusy)
    }

    /// Result of grouping a pid's windows into native tab stacks.
    /// `keep[i]` is false for background-tab windows folded into their front tab
    /// (collapse mode only). `siblingIndices[front]` lists the background-tab
    /// indices folded under that kept front window, so the caller can attach
    /// them as `tabWindows` for the `\` peek. `tabSibling[i]` is true for
    /// background tabs kept as their own rows (expand mode only) — the flag that
    /// exempts them from the phantom-window filter, since a tabbed-away window
    /// is spaceless just like an Electron helper.
    struct TabResolution {
        let keep: [Bool]
        let siblingIndices: [Int: [Int]]
        let tabSibling: [Bool]
    }

    /// How far a tabbed-away window's stale frame may drift from the group's
    /// on-screen frame and still count as the same tab stack. Some apps
    /// (CotEditor, issue #81) never update a background tab's NSWindow frame
    /// after merging, so it keeps the pre-merge cascade offset (~21pt);
    /// Finder/Terminal keep siblings byte-identical. 50pt matches AltTab's
    /// tab-sibling tolerance and stays well under any deliberate window offset.
    static let tabFrameTolerance: CGFloat = 50

    /// Ghostty on macOS 27 left a background tab 1pt shorter than its front
    /// tab (1875x1177 vs 1875x1178), which kept it as its own row.
    static let tabSizeTolerance: CGFloat = 2

    // Quill exposes its offscreen networking surface as a standard window
    // (#210). Only look up the owner for this exact title.
    static func isQuillProxy(title: String, bundleID: @autoclosure () -> String?) -> Bool {
        guard title == "Networking Proxy Window" else { return false }
        return bundleID() == "com.quillmeetings.Quill-desktop"
    }

    static func isNearTabFrame(_ frame: CGRect, _ front: CGRect) -> Bool {
        abs(frame.width - front.width) <= tabSizeTolerance
            && abs(frame.height - front.height) <= tabSizeTolerance
            && abs(frame.origin.x - front.origin.x) <= tabFrameTolerance
            && abs(frame.origin.y - front.origin.y) <= tabFrameTolerance
    }

    /// Indices whose Space membership `resolveTabStacks` needs: ordered-out
    /// windows sitting near another window's frame that the exact-frame brute
    /// rule alone can't classify. That covers AX-listed tabs (the Sonoma shape),
    /// brute-only tabs whose stale frame drifted off the group's (CotEditor),
    /// and a whole group ordered out on another Space or hidden, where the front
    /// tab is found by its Space (#301). Empty, the common case, means the
    /// caller skips the per-window `CGSCopySpacesForWindows` IPCs entirely.
    /// Pure, so the gate is unit-testable.
    static func tabSpaceQueryIndices(frames: [CGRect?], fromAXList: [Bool], onscreen: [Bool], fullscreen: [Bool]) -> [Int] {
        let n = frames.count
        // Exact frames of AX-listed windows: a brute-only window at one of these
        // is folded by the exact rule with no Space data needed. A fullscreen
        // window anchors only the near-frame rule, so its tabs need their Space.
        var axFrames = Set<String>()
        for i in 0..<n where fromAXList[i] && !fullscreen[i] {
            if let f = frames[i] { axFrames.insert(frameKey(f)) }
        }
        var indices: [Int] = []
        for i in 0..<n where !onscreen[i] {
            guard let f = frames[i] else { continue }
            if !fromAXList[i] && axFrames.contains(frameKey(f)) { continue }
            let hasNearPeer = (0..<n).contains { j in
                guard j != i, let peer = frames[j] else { return false }
                return isNearTabFrame(f, peer)
            }
            if hasNearPeer { indices.append(i) }
        }
        return indices
    }

    /// Decide which windows to surface and which are native background tabs.
    /// Pure (no AX/CGS) so it is unit-testable. `frames[i] == nil` means the
    /// window is unframeable or minimized and is never treated as a tab.
    /// A `fullscreen` window is never a tab and anchors only the near-frame rule:
    /// a zoomed window on the desktop has exactly the fullscreen frame (#301).
    ///
    /// A window is a background tab when either:
    /// - it is brute-only at the *exact* frame of an AX-listed window — AppKit
    ///   lists only the front tab, so the brute scan is the only place
    ///   background tabs surface on current macOS. Two real overlapping
    ///   windows are both AX-listed, so issue #10 stays safe. Or:
    /// - it is ordered out (`onscreen[i] == false`) *near* a front's frame (size
    ///   within `tabSizeTolerance`, origin within `tabFrameTolerance`) and
    ///   WindowServer reports it *spaceless*. A front is an ordered-in AX-listed
    ///   window, or one that resolves to a Space (`onSpace`): a hidden app has
    ///   nothing ordered in, and on another Space nothing is AX-listed (#301). This
    ///   catches the shapes the exact rule misses (issue #81): apps that leave
    ///   a background tab's frame at its stale pre-merge cascade offset
    ///   (CotEditor), and macOS builds that AX-list every tab window (Sonoma).
    ///   Ordered-in windows (real overlapping windows, issue #10) and windows
    ///   that resolve to *any* Space are never folded — a real window mid
    ///   fullscreen-exit is briefly ordered out at a cascade-near frame while
    ///   still resolving to the current Space, and folding it dropped it from
    ///   the switcher until an unrelated event re-scanned the app (issue #148).
    ///
    /// - expand: every window is kept as its own row (one entry per tab);
    ///   background tabs are flagged `tabSibling` instead of folded.
    /// - collapse: background tabs are dropped and recorded as siblings of
    ///   their front window. Brute-only windows matching no AX-listed window
    ///   are kept (e.g. fullscreen windows the public list misses), preserving
    ///   prior behavior.
    ///
    /// `stageManager` disables the near-frame rule only: Stage Manager orders
    /// every off-stage window out, so "ordered out near an ordered-in front" no
    /// longer implies "tabbed away" and would fold the user's real windows out of
    /// the switcher (#116 — TextEdit/browser windows cascade ~20–29pt apart, well
    /// inside `tabFrameTolerance`). The exact-frame brute-only rule is untouched,
    /// so ordinary native tab groups still collapse while Stage Manager is on;
    /// only the #81 stale-frame shapes stay expanded until it is turned off.
    static func resolveTabStacks(
        frames: [CGRect?],
        fromAXList: [Bool],
        onscreen: [Bool],
        fullscreen: [Bool],
        spaceless: [Bool],
        onSpace: [Bool],
        expand: Bool,
        stageManager: Bool = false
    ) -> TabResolution {
        let n = frames.count
        // Exact-frame front: the ordered-in AX-listed window (the visible front
        // tab) when present, else the first AX-listed one (prior behavior).
        var frontForFrame: [String: Int] = [:]
        for i in 0..<n where fromAXList[i] && !fullscreen[i] {
            guard let f = frames[i] else { continue }
            let key = frameKey(f)
            if let current = frontForFrame[key] {
                if !onscreen[current] && onscreen[i] { frontForFrame[key] = i }
            } else {
                frontForFrame[key] = i
            }
        }
        let nearFronts = (0..<n).filter { frames[$0] != nil && (fromAXList[$0] && onscreen[$0] || onSpace[$0]) }
        var isTab = [Bool](repeating: false, count: n)
        var siblings: [Int: [Int]] = [:]
        for i in 0..<n {
            guard let f = frames[i], !fullscreen[i] else { continue }
            var front: Int?
            if !fromAXList[i], let exact = frontForFrame[frameKey(f)], exact != i {
                front = exact
            } else if !stageManager, !onscreen[i], spaceless[i],
                      let near = nearFronts.first(where: { $0 != i && isNearTabFrame(f, frames[$0]!) }) {
                front = near
            }
            if let front {
                isTab[i] = true
                siblings[front, default: []].append(i)
            }
        }
        if expand {
            return TabResolution(keep: [Bool](repeating: true, count: n), siblingIndices: [:], tabSibling: isTab)
        }
        var keep = [Bool](repeating: true, count: n)
        for i in 0..<n where isTab[i] { keep[i] = false }
        return TabResolution(keep: keep, siblingIndices: siblings, tabSibling: [Bool](repeating: false, count: n))
    }

    static func isSmallUntitledDialog(subrole: String, title: String, size: CGSize?) -> Bool {
        guard subrole == kAXDialogSubrole as String, title.isEmpty, let size else { return false }
        return size.width > 0 && size.width < Self.junkSurfaceSide && size.height > 0 && size.height < Self.junkSurfaceSide
    }

    private static func isChromelessDialog(_ window: AXUIElement) -> Bool {
        let attributes = [kAXMainAttribute, kAXModalAttribute, kAXCloseButtonAttribute] as CFArray
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(window, attributes, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
              let values = valuesRef as? [AnyObject] else { return false }
        return isChromelessDialog(values: values)
    }

    /// True when AXMain and AXModal read false and AXCloseButton reads kAXErrorNoValue;
    /// any failed read keeps the window.
    static func isChromelessDialog(values: [AnyObject]) -> Bool {
        guard values.count == 3, (values[0] as? Bool) == false, (values[1] as? Bool) == false,
              CFGetTypeID(values[2]) == AXValueGetTypeID() else { return false }
        var closeButtonError = AXError.success
        return AXValueGetValue(values[2] as! AXValue, .axError, &closeButtonError) && closeButtonError == .noValue
    }

    /// Title of a window whose own AXTitle is blank, read from its first child group:
    /// Chromium PWA windows (#317) put the page title there and leave the window's empty.
    static func contentTitle(of window: AXUIElement, timeout: Float) -> String {
        var children: CFArray?
        guard AXUIElementCopyAttributeValues(window, kAXChildrenAttribute as CFString, 0, 1, &children) == .success,
              let child = (children as? [AXUIElement])?.first else { return "" }
        AXUIElementSetMessagingTimeout(child, timeout)
        var valuesRef: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(child, [kAXRoleAttribute, kAXTitleAttribute] as CFArray,
                                                     AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
              let values = valuesRef as? [AnyObject], values.count == 2,
              (values[0] as? String) == (kAXGroupRole as String) else { return "" }
        return (values[1] as? String) ?? ""
    }

    /// Decode a window's (position, size) for dedup, rounded to whole pixels —
    /// tab-sibling NSWindows occasionally differ by a sub-pixel due to
    /// autosize; the visual outline is identical. Returns nil when either
    /// attribute is missing or fails to decode — defaults to "keep the window"
    /// rather than collapsing on incomplete data.
    static func frameFromAttributes(_ posValue: AnyObject, _ sizeValue: AnyObject) -> CGRect? {
        frameFromAttributes(posValue, size: sizeFromAttribute(sizeValue))
    }

    private static func sizeFromAttribute(_ value: AnyObject) -> CGSize? {
        guard CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        guard AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    private static func frameFromAttributes(_ posValue: AnyObject, size: CGSize?) -> CGRect? {
        guard let size, CFGetTypeID(posValue) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        guard AXValueGetValue(posValue as! AXValue, .cgPoint, &origin) else { return nil }
        return CGRect(
            x: origin.x.rounded(), y: origin.y.rounded(),
            width: size.width.rounded(), height: size.height.rounded()
        )
    }

    /// Exact-match dictionary key for a (rounded) window frame.
    private static func frameKey(_ f: CGRect) -> String {
        "\(Int(f.origin.x)),\(Int(f.origin.y)),\(Int(f.width)),\(Int(f.height))"
    }

    /// Re-orders the AX-derived window list to match the on-screen
    /// z-order from `snapshotCGWindowMap` (front-to-back).
    /// Windows missing a CG id, or off screen (minimized, hidden, on
    /// another Space) keep their original AX-relative
    /// order at the tail — that's the same fallback behavior as before
    /// the z-order pass, just applied to a smaller subset.
    private static func sortedByZOrder(_ infos: [WindowInfo], cgZOrder: [CGWindowID]) -> [WindowInfo] {
        guard !cgZOrder.isEmpty, infos.count > 1 else { return infos }
        var rank: [CGWindowID: Int] = [:]
        rank.reserveCapacity(cgZOrder.count)
        for (i, wid) in cgZOrder.enumerated() { rank[wid] = i }

        let indexed = infos.enumerated().map { (offset, info) -> (rank: Int, fallback: Int, info: WindowInfo) in
            let wid = info.cgWindowID
            let r = (wid != 0 ? rank[wid] : nil) ?? Int.max
            return (r, offset, info)
        }
        return indexed.sorted { lhs, rhs in
            if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
            return lhs.fallback < rhs.fallback
        }.map { $0.info }
    }

    /// Document editors can expose a file reference on the tab itself.
    /// Keep paths out of the strip and never infer identity from sibling order.
    static func tabTitle(_ title: String?, document: String?, filename: String?) -> String {
        if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return title }
        if let filename, !filename.isEmpty { return (filename as NSString).lastPathComponent }
        guard let document else { return "" }
        if document.hasPrefix("/") { return (document as NSString).lastPathComponent }
        guard let url = URL(string: document), url.isFileURL else { return "" }
        return url.lastPathComponent
    }

    /// Fetch a tab group's `AXTab` children with their titles, ordered the way
    /// the user sees them: left to right on screen. `AXTabs` reports the tab
    /// group's internal order, which stops matching the tab bar as soon as tabs
    /// are dragged around, so the on-screen x position is the ground truth.
    /// Elements and titles stay paired — the caller activates `tabs[i]` for the
    /// strip entry it drew from `titles[i]`.
    ///
    /// Each tab is a separate AX element so the call is N IPCs (position rides
    /// along in the same round trip as the title). Never call it from the main
    /// thread: the drill-in reads a cached order, and the background scan pays
    /// it via `orderedTabWindows`.
    static func orderedTabs(_ tabs: [AXUIElement]) -> (tabs: [AXUIElement], titles: [String]) {
        let attrs = [kAXTitleAttribute, kAXPositionAttribute, kAXDocumentAttribute, kAXFilenameAttribute] as CFArray
        var entries: [(tab: AXUIElement, title: String, origin: CGFloat?, offset: Int)] = []
        entries.reserveCapacity(tabs.count)
        for (offset, tab) in tabs.enumerated() {
            AXUIElementSetMessagingTimeout(tab, Self.confirmedTimeout)
            var valuesRef: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(tab, attrs, AXCopyMultipleAttributeOptions(rawValue: 0), &valuesRef) == .success,
                  let values = valuesRef as? [AnyObject], values.count == 4 else {
                entries.append((tab, "", nil, offset))
                continue
            }
            var point = CGPoint.zero
            let hasOrigin = CFGetTypeID(values[1]) == AXValueGetTypeID()
                && AXValueGetValue(values[1] as! AXValue, .cgPoint, &point)
            let title = tabTitle(values[0] as? String, document: values[2] as? String, filename: values[3] as? String)
            entries.append((tab, title, hasOrigin ? point.x : nil, offset))
        }
        // A tab bar that reports no positions (or only some) keeps the AX order
        // rather than shuffling half the strip against a missing coordinate.
        if entries.contains(where: { $0.origin == nil }) {
            return (entries.map(\.tab), entries.map(\.title))
        }
        let sorted = entries.sorted {
            $0.origin == $1.origin ? $0.offset < $1.offset : ($0.origin ?? 0) < ($1.origin ?? 0)
        }
        return (sorted.map(\.tab), sorted.map(\.title))
    }

    /// Reorders native window tabs (Finder, Terminal) the way their tab bar
    /// shows them. Those apps expose no `AXTabs`: every tab is its own window
    /// and only the front one carries the bar, an `AXTabGroup` child holding one
    /// `AXRadioButton` per tab. Those buttons do carry an on-screen x, so
    /// `orderedTabs` sorts them exactly as it sorts a real tab group, and
    /// `orderTabWindows(_:byTitles:)` matches the windows to them.
    ///
    /// Costs two children fetches, one role read per window child and per tab
    /// button, and one attribute read per button — measured at 0.3ms for a
    /// two-tab Finder window. It runs on the background scan that builds the tab
    /// stack, so the drill-in stays a cache read.
    static func orderedTabWindows(front: AXUIElement, windows: [TabWindowRef]) -> [TabWindowRef] {
        guard windows.count > 1, let bar = tabBar(of: front) else { return windows }
        let buttons = children(of: bar).filter { role(of: $0) == kAXRadioButtonRole }
        guard buttons.count > 1 else { return windows }
        return orderTabWindows(windows, byTitles: orderedTabs(buttons).titles)
    }

    /// Puts `windows` in the order their titles appear in `titles`. Duplicate
    /// titles (two tabs on the same folder) keep their relative order.
    ///
    /// The bar has to account for every window: a title the bar doesn't name
    /// means the two lists describe different things (Terminal shows a shorter
    /// tab title than its window title, a tab was closed mid-scan), and a
    /// partial match would silently drop that window to the end rather than
    /// leave the strip alone.
    static func orderTabWindows(_ windows: [TabWindowRef], byTitles titles: [String]) -> [TabWindowRef] {
        var remaining = windows
        var ordered: [TabWindowRef] = []
        ordered.reserveCapacity(windows.count)
        for title in titles {
            guard let match = remaining.firstIndex(where: { $0.title == title }) else { continue }
            ordered.append(remaining.remove(at: match))
        }
        return ordered.count == windows.count ? ordered : windows
    }

    /// The window's own tab bar, if AppKit's native window tabbing put one there.
    private static func tabBar(of window: AXUIElement) -> AXUIElement? {
        children(of: window).first { role(of: $0) == kAXTabGroupRole }
    }

    private static func role(of element: AXUIElement) -> String? {
        var value: AnyObject?
        AXUIElementSetMessagingTimeout(element, Self.confirmedTimeout)
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: AnyObject?
        AXUIElementSetMessagingTimeout(element, Self.confirmedTimeout)
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else {
            return []
        }
        return (value as? [AXUIElement]) ?? []
    }

    /// Recursively locate a window's tab buttons. Apps that use AppKit's native
    /// window-tab feature (Finder, Terminal, some older browsers) expose
    /// `AXTabs` directly on the window, but Safari/Chrome/Arc/Edge nest their
    /// tab strip several levels deep inside an `AXTabGroup`. DFS through the
    /// AX tree with a depth cap so a deep but tab-less hierarchy doesn't burn
    /// time, and return the first non-empty `AXTabs` we find.
    static func tabs(in window: AXUIElement) -> [AXUIElement] {
        if let direct = tabsAttribute(of: window), direct.count > 1 {
            return direct
        }
        return findTabsRecursive(in: window, depth: 0)
    }

    private static let tabSearchMaxDepth = 6

    private static func tabsAttribute(of element: AXUIElement) -> [AXUIElement]? {
        var value: AnyObject?
        AXUIElementSetMessagingTimeout(element, Self.confirmedTimeout)
        guard AXUIElementCopyAttributeValue(element, kAXTabsAttribute as CFString, &value) == .success,
              let arr = value as? [AXUIElement], !arr.isEmpty else {
            return nil
        }
        return arr
    }

    private static func findTabsRecursive(in element: AXUIElement, depth: Int) -> [AXUIElement] {
        guard depth < tabSearchMaxDepth else { return [] }
        for child in children(of: element) {
            if let tabs = tabsAttribute(of: child), tabs.count > 1 {
                return tabs
            }
            let nested = findTabsRecursive(in: child, depth: depth + 1)
            if !nested.isEmpty { return nested }
        }
        return []
    }
}
