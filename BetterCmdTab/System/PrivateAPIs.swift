import AppKit
import ApplicationServices
import CoreGraphics
import CoreServices
import Darwin

/// Runtime-resolved bindings for Apple private APIs used to discover windows
/// that the public `kAXWindowsAttribute` query misses (e.g. fullscreen windows
/// living on their own Spaces) and to raise a specific window across Spaces.
/// dlsym-based so the Xcode project does not need an extra linker flag or
/// bridging header.
enum PrivateAPI {
    /// Dynamic-loader handles are immutable process-lifetime capabilities. Raw
    /// pointers are not modeled as `Sendable`, even though `dlsym` permits
    /// concurrent reads from a live handle, so contain that audited guarantee in
    /// one wrapper instead of marking every resolved function unsafe.
    private struct DynamicHandle: @unchecked Sendable {
        let raw: UnsafeMutableRawPointer?
    }

    private static let rtldDefaultHandle = DynamicHandle(
        raw: UnsafeMutableRawPointer(bitPattern: -2)
    )
    private static let skyLight = DynamicHandle(
        raw: dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW)
    )

    private static func sym<T>(_ name: String, in handle: DynamicHandle) -> T? {
        guard let h = handle.raw, let p = dlsym(h, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }

    // MARK: - HIServices (private)

    private static let axCreateWithRemoteTokenFn: (@convention(c) (CFData) -> Unmanaged<AXUIElement>?)? =
        sym("_AXUIElementCreateWithRemoteToken", in: rtldDefaultHandle)
    private static let axGetWindowFn: (@convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError)? =
        sym("_AXUIElementGetWindow", in: rtldDefaultHandle)

    /// Build a remote-token AXUIElement for `(pid, axId)`. Token format is 20
    /// bytes: pid (Int32 LE) | 0 (Int32 LE) | 0x636f636f (Int32 LE) | axId (UInt64 LE).
    static func axElement(pid: pid_t, axId: UInt64) -> AXUIElement? {
        guard let fn = axCreateWithRemoteTokenFn else { return nil }
        var token = Data(count: 20)
        var pidVal = pid
        var zero: Int32 = 0
        var magic: Int32 = 0x636f636f
        var id = axId
        token.replaceSubrange(0..<4, with: withUnsafeBytes(of: &pidVal) { Data($0) })
        token.replaceSubrange(4..<8, with: withUnsafeBytes(of: &zero) { Data($0) })
        token.replaceSubrange(8..<12, with: withUnsafeBytes(of: &magic) { Data($0) })
        token.replaceSubrange(12..<20, with: withUnsafeBytes(of: &id) { Data($0) })
        return fn(token as CFData)?.takeRetainedValue()
    }

    /// AX → CGWindowID. Returns 0 on failure.
    static func cgWindowId(of element: AXUIElement) -> CGWindowID {
        guard let fn = axGetWindowFn else { return 0 }
        var id: CGWindowID = 0
        let err = fn(element, &id)
        return err == .success ? id : 0
    }

    // MARK: - SkyLight: cross-Space window raise

    private static let setFrontProcFn: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, CGWindowID, Int32) -> CGError)? =
        sym("_SLPSSetFrontProcessWithOptions", in: skyLight)
    private static let postEventFn: (@convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError)? =
        sym("SLPSPostEventRecordTo", in: skyLight)
    // GetProcessForPID is deprecated past macOS 10.9 and the Swift importer
    // hides it — pull the symbol via dlsym instead.
    private static let getProcessForPIDFn: (@convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus)? =
        sym("GetProcessForPID", in: rtldDefaultHandle)

    // MARK: - SkyLight: native symbolic-hotkey suppression (⌘Tab)

    // (hotKeyID, isEnabled) -> CGError. Toggles a macOS native symbolic hotkey
    // such as ⌘Tab at the WindowServer level.
    private static let setSymbolicHotKeyEnabledFn: (@convention(c) (Int32, Bool) -> CGError)? =
        sym("CGSSetSymbolicHotKeyEnabled", in: skyLight)

    /// macOS symbolic-hotkey ids we override. Discoverable via
    /// `CGSGetSymbolicHotKeyValue` over the first few hundred ids; these three
    /// back ⌘Tab (next app), ⌘⇧Tab (previous app) and ⌘` (next window in app).
    enum SymbolicHotKey: Int32 {
        case commandTab = 1
        case commandShiftTab = 2
        case commandKeyAboveTab = 6
    }

    /// Enable/disable a macOS native symbolic hotkey. Disabling ⌘Tab at the
    /// WindowServer is the *only* way to keep the native switcher from firing
    /// while another app holds Secure Event Input: in that state a `CGEventTap`
    /// never receives the Tab `keyDown` (TN2150), so consuming the event — the
    /// way we normally suppress the native switcher — can't run. Returns false
    /// when the private symbol is unavailable, so callers degrade to tap-only.
    ///
    /// Note: the effect **persists after the app quits**, so whatever is
    /// disabled here must be re-enabled on teardown.
    @discardableResult
    static func setSymbolicHotKey(_ key: SymbolicHotKey, enabled: Bool) -> Bool {
        guard let fn = setSymbolicHotKeyEnabledFn else { return false }
        return fn(key.rawValue, enabled) == .success
    }

    /// Bulk variant of `setSymbolicHotKey` for a set of native hotkeys.
    static func setNativeCommandTabEnabled(_ enabled: Bool, _ keys: [SymbolicHotKey]) {
        for key in keys { setSymbolicHotKey(key, enabled: enabled) }
    }

    // MARK: - SkyLight: no-animation Space switch

    // `CGSConnectionID` is a plain `int`.
    private static let mainConnectionFn: (@convention(c) () -> Int32)? =
        sym("CGSMainConnectionID", in: skyLight)
    // (cid, CGSSpaceMask, CFArray<window ids>) -> CFArray<space ids>
    private static let copySpacesForWindowsFn: (@convention(c) (Int32, Int32, CFArray) -> Unmanaged<CFArray>?)? =
        sym("CGSCopySpacesForWindows", in: skyLight)
    // (cid) -> CFArray of per-display dicts; each carries an ordered "Spaces"
    // array (space dicts keyed by "ManagedSpaceID"/"id64") and a "Current Space"
    // dict. Used to
    // turn the target window's Space into a signed left/right step count from
    // the display's current Space, which the synthetic swipe below then walks.
    private static let copyManagedDisplaySpacesFn: (@convention(c) (Int32) -> Unmanaged<CFArray>?)? =
        sym("CGSCopyManagedDisplaySpaces", in: skyLight)
    // (cid) -> the focused Space id. Identifies which display the synthetic
    // swipe will move, so we only post one for jumps within that display.
    private static let getActiveSpaceFn: (@convention(c) (Int32) -> UInt64)? =
        sym("CGSGetActiveSpace", in: skyLight)
    // (cid) -> the active (bright) menu bar's display UUID string. Tracks the
    // FOCUSED display — keyboard focus / frontmost window — NOT the cursor,
    // unlike CGSGetActiveSpace. Backs opening the switcher on the active monitor.
    private static let copyActiveMenuBarDisplayFn: (@convention(c) (Int32) -> Unmanaged<CFString>?)? =
        sym("SLSCopyActiveMenuBarDisplayIdentifier", in: skyLight)
    // (cid, CFArray<window ids>, CFArray<space ids>) -> Void. Adds the windows
    // to the given Spaces WITHOUT dropping existing memberships. Re-sticks the
    // switcher panel onto every visible Space after WindowServer collapses its
    // canJoinAllSpaces membership (#46).
    private static let addWindowsToSpacesFn: (@convention(c) (Int32, CFArray, CFArray) -> Void)? =
        sym("CGSAddWindowsToSpaces", in: skyLight)

    // MARK: - SkyLight: window capture

    // (cid, window ids, count, capture options) -> CFArray<CGImage>; only the first id is honoured.
    private static let hwCaptureWindowListFn: (@convention(c) (Int32, UnsafeMutablePointer<CGWindowID>, UInt32, UInt32) -> Unmanaged<CFArray>?)? =
        sym("CGSHWCaptureWindowList", in: skyLight)

    /// WindowServer snapshot of one window at its point size (`nominalResolution`) or its
    /// backing resolution, or nil when the symbol is missing or Screen Recording is denied.
    /// Synchronous; call it off the main thread.
    static func captureWindowImage(_ wid: CGWindowID, nominalResolution: Bool) -> CGImage? {
        guard let mainConnection = mainConnectionFn, let capture = hwCaptureWindowListFn else { return nil }
        var windowID = wid
        let ignoreGlobalClipShape: UInt32 = 1 << 11
        // Without fullSize, Stage Manager skews the frame.
        let fullSize: UInt32 = 1 << 19
        // Without offScreen, Show Desktop clips the frame to the visible strip.
        let offScreen: UInt32 = 1 << 15
        let nominal: UInt32 = nominalResolution ? 1 << 9 : 0
        let options = ignoreGlobalClipShape | fullSize | offScreen | nominal
        let images = capture(mainConnection(), &windowID, 1, options)?.takeRetainedValue() as? [CGImage]
        return images?.first
    }

    // MARK: - SkyLight: current-Space queries (read-only)

    /// The id of the currently focused Space, or nil when the private API is
    /// unavailable. Used by the "only current Space" switcher filter.
    static func activeSpace() -> UInt64? {
        guard let mainConnection = mainConnectionFn, let getActive = getActiveSpaceFn else { return nil }
        let space = getActive(mainConnection())
        return space == 0 ? nil : space
    }

    /// The current Space of the display under the pointer, or nil when the private
    /// API is unavailable. On macOS 27 `activeSpace()` stays on the focused display until
    /// a click on another one, so a panel on the cursor's monitor listed the focused monitor's windows (#260).
    static func spaceUnderCursor() -> UInt64? {
        guard let cursor = CGEvent(source: nil)?.location else { return nil }
        var displayID: CGDirectDisplayID = 0
        var count: UInt32 = 0
        guard CGGetDisplaysWithPoint(cursor, 1, &displayID, &count) == .success, count == 1,
              let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else { return nil }
        return managedSpace(identifier: CFUUIDCreateString(nil, uuid) as String)
    }

    static func menuBarSpace() -> UInt64? {
        guard let identifier = menuBarIdentifier() else { return nil }
        return managedSpace(identifier: identifier)
    }

    private static func managedSpace(identifier: String) -> UInt64? {
        guard let mainConnection = mainConnectionFn,
              let copyDisplays = copyManagedDisplaySpacesFn,
              let cfDisplays = copyDisplays(mainConnection())?.takeRetainedValue() else { return nil }
        let displays = (cfDisplays as NSArray).compactMap { $0 as? [String: Any] }
        return currentSpace(ofDisplay: identifier, in: displays)
    }

    /// The "Current Space" of the `CGSCopyManagedDisplaySpaces` entry for a display UUID.
    /// With "Displays have separate Spaces" off there is one entry, "Main", for every display. Pure.
    static func currentSpace(ofDisplay uuid: String, in displays: [[String: Any]]) -> UInt64? {
        let display = displays.count == 1
            ? displays.first
            : displays.first { $0["Display Identifier"] as? String == uuid }
        guard let current = display?["Current Space"] as? [String: Any] else { return nil }
        return spaceId(current)
    }

    /// The Spaces currently on screen: each display's "Current Space" from
    /// `CGSCopyManagedDisplaySpaces` (#57 — the "visible Spaces" switcher
    /// filter), *plus the Spaces grouped with it* (see `spaceGroup`). A
    /// single-monitor setup with no full-screen app yields the same id as
    /// `activeSpace()`. Empty when the private API is unavailable — callers must
    /// treat that as "unknown" and degrade, same as a nil `activeSpace()`. One
    /// CGS round-trip, no per-window IPC.
    static func visibleSpaces() -> Set<UInt64> {
        guard let mainConnection = mainConnectionFn,
              let copyDisplays = copyManagedDisplaySpacesFn,
              let cfDisplays = copyDisplays(mainConnection())?.takeRetainedValue() else { return [] }
        var spaces = Set<UInt64>()
        for display in (cfDisplays as NSArray).compactMap({ $0 as? [String: Any] }) {
            guard let current = display["Current Space"] as? [String: Any], let id = spaceId(current) else { continue }
            let ordered = ((display["Spaces"] as? [[String: Any]]) ?? []).compactMap { dict -> (id: UInt64, isDesktop: Bool)? in
                guard let spaceId = spaceId(dict) else { return nil }
                return (spaceId, ((dict["type"] as? NSNumber)?.intValue ?? 0) == 0)
            }
            spaces.formUnion(spaceGroup(containing: id, orderedSpaces: ordered))
        }
        return spaces
    }

    /// The Spaces that share a display "place" with `current`: a desktop Space
    /// and the full-screen/tiled Spaces created from it, which WindowServer
    /// lists right after it in the display's ordered `Spaces` array.
    ///
    /// Going full screen must not empty the switcher: the desktop underneath is
    /// no longer WindowServer-visible, so a literal per-display "Current Space"
    /// hid every other window while a full-screen app was focused — and hid the
    /// full-screen window itself while its desktop was focused. Grouping the two
    /// makes "Visible Spaces" mean "this desktop, however it's being shown".
    ///
    /// Pure, so the grouping is unit-testable. Falls back to `[current]` when the
    /// display's Space list is missing or doesn't contain it.
    static func spaceGroup(containing current: UInt64, orderedSpaces: [(id: UInt64, isDesktop: Bool)]) -> Set<UInt64> {
        var group: [UInt64] = []
        for space in orderedSpaces {
            if space.isDesktop {
                if group.contains(current) { break }
                group = [space.id]
            } else {
                group.append(space.id)
            }
        }
        return group.contains(current) ? Set(group) : [current]
    }

    /// The CoreGraphics display id of the monitor whose menu bar is currently
    /// active (the bright one) — i.e. the display the user is working on. This is
    /// the *focused* display: it follows keyboard focus / the frontmost window,
    /// NOT the mouse. Hovering the pointer over another monitor leaves that
    /// monitor's menu bar dimmed and does not change this result.
    ///
    /// Resolves via `SLSCopyActiveMenuBarDisplayIdentifier` (a display UUID, or
    /// the literal "Main"), mapped to a `CGDirectDisplayID`. This is deliberately
    /// NOT `CGSGetActiveSpace`, whose active-Space id tracks the display under
    /// the cursor — using that made the switcher follow the mouse onto a dimmed
    /// monitor instead of staying on the active (bright-menu-bar) one.
    ///
    /// Returns nil — so the caller falls back to the focused-window/cursor chain
    /// — when the private API is unavailable or the identifier can't be placed on
    /// a live display. CGS/CoreGraphics only (no AppKit) so it is safe to call
    /// off the main thread, where the switcher resolves its target screen.
    static func activeMenuBarDisplayID() -> CGDirectDisplayID? {
        menuBarIdentifier().flatMap(displayID(forManagedIdentifier:))
    }

    private static func menuBarIdentifier() -> String? {
        guard let mainConnection = mainConnectionFn,
              let copyMenuBarDisplay = copyActiveMenuBarDisplayFn,
              let identifier = copyMenuBarDisplay(mainConnection())?.takeRetainedValue() else { return nil }
        return identifier as String
    }

    /// Map a SkyLight "Display Identifier" (e.g. from
    /// `SLSCopyActiveMenuBarDisplayIdentifier`) to a CG display id. The value is
    /// the literal "Main" on some macOS builds, otherwise a display UUID string
    /// matched against the online displays' UUIDs. nil when no online display
    /// matches (e.g. unplugged between query and lookup).
    private static func displayID(forManagedIdentifier identifier: String) -> CGDirectDisplayID? {
        if identifier == "Main" { return CGMainDisplayID() }
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return nil }
        for id in ids {
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { continue }
            if (CFUUIDCreateString(nil, uuid) as String) == identifier { return id }
        }
        return nil
    }

    /// Classify each window id by Space membership in a single CGS pass.
    /// `resolved[wid]` is its Space when the window belongs to exactly one
    /// (`count == 1`); `spaceless` holds the wids WindowServer *positively*
    /// reports as belonging to zero Spaces (`count == 0`) — a never-mapped
    /// window, the phantom signal. Multi-Space (All Desktops / sticky,
    /// `count > 1`) windows and windows whose query fails are in NEITHER set: a
    /// sticky window is on the current Space by definition and a failed query is
    /// unknown, so callers keep both. Both sets are empty when the private API is
    /// unavailable (callers degrade to showing every window).
    static func spaceMembership(forWindows wids: [CGWindowID]) -> (resolved: [CGWindowID: UInt64], spaceless: Set<CGWindowID>) {
        guard !wids.isEmpty,
              let mainConnection = mainConnectionFn,
              let copySpaces = copySpacesForWindowsFn else { return ([:], []) }
        let cid = mainConnection()
        var resolved: [CGWindowID: UInt64] = [:]
        var spaceless = Set<CGWindowID>()
        resolved.reserveCapacity(wids.count)
        for wid in wids where wid != 0 {
            // Query one window at a time: `CGSCopySpacesForWindows` returns the
            // union of Spaces for the whole input array, so a single call can't
            // be attributed back to individual windows.
            let list = [NSNumber(value: wid)] as CFArray
            guard let spaces = copySpaces(cid, 0x7, list)?.takeRetainedValue() else { continue }
            let count = CFArrayGetCount(spaces)
            if count == 0 {
                // Positively belongs to no Space — a never-mapped phantom window.
                spaceless.insert(wid)
            } else if count == 1, let raw = CFArrayGetValueAtIndex(spaces, 0) {
                let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
                var space: UInt64 = 0
                if CFNumberGetValue(number, .sInt64Type, &space), space != 0 {
                    resolved[wid] = space
                }
            }
            // count > 1: a multi-Space (All Desktops) window is on the current
            // Space by definition — leave it in neither set so the filter keeps it.
        }
        return (resolved, spaceless)
    }

    /// Re-assert that `wid` lives on every currently-visible Space (each
    /// display's current Space). WindowServer collapses a `.canJoinAllSpaces`
    /// panel's sticky membership down to a single Space when the Space topology
    /// changes — e.g. quitting a full-screen app destroys its Space (#46) — so
    /// the panel then draws nothing on any other Space though switching keeps
    /// working. Re-writing `collectionBehavior` from AppKit does not undo the
    /// collapse (four prior attempts); adding the window straight back via CGS
    /// at present() time does. Idempotent, no-op when CGS is missing or no
    /// visible Space resolves.
    static func pinWindowToVisibleSpaces(_ wid: CGWindowID) {
        guard wid != 0,
              let mainConnection = mainConnectionFn,
              let addToSpaces = addWindowsToSpacesFn else { return }
        let spaces = visibleSpaces()
        guard !spaces.isEmpty else { return }
        let windows = [NSNumber(value: wid)] as CFArray
        let spaceList = spaces.map { NSNumber(value: $0) } as CFArray
        addToSpaces(mainConnection(), windows, spaceList)
    }

    /// One-shot startup diagnostic. Returns the list of dlsym symbols that
    /// failed to resolve, so AppDelegate can surface a single warning instead
    /// of every call site silently no-opping.
    static func selfCheck() -> [String] {
        var missing: [String] = []
        if axCreateWithRemoteTokenFn == nil { missing.append("_AXUIElementCreateWithRemoteToken") }
        if axGetWindowFn == nil { missing.append("_AXUIElementGetWindow") }
        if setFrontProcFn == nil { missing.append("_SLPSSetFrontProcessWithOptions") }
        if postEventFn == nil { missing.append("SLPSPostEventRecordTo") }
        if getProcessForPIDFn == nil { missing.append("GetProcessForPID") }
        if mainConnectionFn == nil { missing.append("CGSMainConnectionID") }
        if copySpacesForWindowsFn == nil { missing.append("CGSCopySpacesForWindows") }
        if copyManagedDisplaySpacesFn == nil { missing.append("CGSCopyManagedDisplaySpaces") }
        if getActiveSpaceFn == nil { missing.append("CGSGetActiveSpace") }
        if copyActiveMenuBarDisplayFn == nil { missing.append("SLSCopyActiveMenuBarDisplayIdentifier") }
        if addWindowsToSpacesFn == nil { missing.append("CGSAddWindowsToSpaces") }
        if setSymbolicHotKeyEnabledFn == nil { missing.append("CGSSetSymbolicHotKeyEnabled") }
        if hwCaptureWindowListFn == nil { missing.append("CGSHWCaptureWindowList") }
        return missing
    }

    /// Resolve the destination once for both the swipe and its completion check.
    static func space(forWindow wid: CGWindowID) -> UInt64? {
        guard wid != 0,
              let mainConnection = mainConnectionFn,
              let copySpaces = copySpacesForWindowsFn else { return nil }

        let cid = mainConnection()

        // The Space the target window lives on.
        let windowList = [NSNumber(value: wid)] as CFArray
        // 0x7 = current | other | user Spaces — search them all.
        guard let spaces = copySpaces(cid, 0x7, windowList)?.takeRetainedValue() else { return nil }
        return swipeDestination(in: spaces)
    }

    /// All Desktops windows have no unique destination. Picking the first
    /// membership can swipe away from a window already on the current Space.
    static func swipeDestination(in spaces: CFArray) -> UInt64? {
        guard CFArrayGetCount(spaces) == 1,
              let raw = CFArrayGetValueAtIndex(spaces, 0) else { return nil }
        let number = Unmanaged<CFNumber>.fromOpaque(raw).takeUnretainedValue()
        var targetSpace: UInt64 = 0
        guard CFNumberGetValue(number, .sInt64Type, &targetSpace), targetSpace != 0 else { return nil }
        return targetSpace
    }

    /// Use a Dock gesture so leaving full screen restores the menu bar.
    /// CGSManagedDisplaySetCurrentSpace skipped that transition.
    /// A synthetic swipe moves whichever display owns the focused Space, so the
    /// step count is anchored there. Returns false when already on `targetSpace`,
    /// when it sits on another display (nil delta — the caller's SLPS raise
    /// handles that, staying menu-bar correct), or when the layout is unresolved.
    @discardableResult
    static func switchToSpace(_ targetSpace: UInt64, instant: Bool = true) -> Bool {
        guard targetSpace != 0,
              let mainConnection = mainConnectionFn,
              let copyDisplays = copyManagedDisplaySpacesFn,
              let getActiveSpace = getActiveSpaceFn else { return false }

        let cid = mainConnection()
        let activeSpace = getActiveSpace(cid)
        guard activeSpace != 0,
              let cfDisplays = copyDisplays(cid)?.takeRetainedValue() else { return false }
        let displays = (cfDisplays as NSArray).compactMap { $0 as? [String: Any] }
        guard let steps = spaceStepDelta(displays: displays, from: activeSpace, to: targetSpace),
              steps != 0 else { return false }

        let magnitude = abs(steps)
        // Match the reference: scale velocity by the jump distance so each of the
        // `magnitude` swipes still commits instantly across several Spaces.
        let velocity = instant ? dockSwipeVelocity * Double(magnitude) : 1.0
        for _ in 0..<magnitude {
            postDockSwipe(rightward: steps > 0, velocity: velocity)
        }
        return true
    }

    /// Switch to the Space on the left (`rightward == false`) or right by posting
    /// one synthetic horizontal Dock-swipe — the same instant path as
    /// `switchToSpace`, but direction-driven rather than window-driven. Backs the
    /// "three-finger swipe switches Spaces" mode.
    static func switchSpace(rightward: Bool) {
        postDockSwipe(rightward: rightward, velocity: dockSwipeVelocity)
    }

    /// Switch one Space left/right, wrapping at the ends: swiping left off the
    /// first Space lands on the last, and vice versa. At an edge it reaches the
    /// far Space by posting `count - 1` swipes the other way (one synthetic swipe
    /// = one Space step, same as the instant Space switch). Falls back to a
    /// single non-wrapping swipe when the Space layout can't be resolved.
    static func switchSpaceWrapping(rightward: Bool) {
        guard let layout = activeDisplaySpaces(), layout.count > 1 else {
            switchSpace(rightward: rightward)
            return
        }
        let target = layout.index + (rightward ? 1 : -1)
        if target >= 0 && target < layout.count {
            postDockSwipe(rightward: rightward, velocity: dockSwipeVelocity)
        } else {
            // Wrap to the opposite end.
            let steps = layout.count - 1
            let velocity = dockSwipeVelocity * Double(steps)
            for _ in 0..<steps {
                postDockSwipe(rightward: !rightward, velocity: velocity)
            }
        }
    }

    static func focusedDesktop() -> DesktopLayout? {
        guard let cid = mainConnectionFn?(), let active = getActiveSpaceFn?(cid), active != 0,
              let displays = copyManagedDisplaySpacesFn?(cid)?.takeRetainedValue() as? [[String: Any]] else { return nil }
        return DesktopLayout.resolve(displays, active: active, displayID: displayID(forManagedIdentifier:))
    }

    /// Keep confirmed multi-Space memberships distinct from a failed lookup.
    static func desktopMembership(_ ids: [CGWindowID]) -> [CGWindowID: Set<UInt64>] {
        guard let cid = mainConnectionFn?(), let copy = copySpacesForWindowsFn else { return [:] }
        var result: [CGWindowID: Set<UInt64>] = [:]
        for id in ids {
            if let spaces = copy(cid, 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() as? [NSNumber] {
                result[id] = Set(spaces.map(\.uint64Value))
            }
        }
        return result
    }

    /// Ordered Space count and the active Space's index on the display that owns
    /// the focused Space (the one a swipe moves). nil when unavailable.
    private static func activeDisplaySpaces() -> (count: Int, index: Int)? {
        guard let mainConnection = mainConnectionFn,
              let getActiveSpace = getActiveSpaceFn,
              let copyDisplays = copyManagedDisplaySpacesFn else { return nil }
        let cid = mainConnection()
        let active = getActiveSpace(cid)
        guard active != 0, let cf = copyDisplays(cid)?.takeRetainedValue() else { return nil }
        let displays = (cf as NSArray).compactMap { $0 as? [String: Any] }
        for display in displays {
            guard let spaceArray = display["Spaces"] as? [Any] else { continue }
            let ids = spaceArray.compactMap { ($0 as? [String: Any]).flatMap(spaceId) }
            guard let idx = ids.firstIndex(of: active) else { continue }
            return (ids.count, idx)
        }
        return nil
    }

    /// On the display that owns `activeSpace` (the one a swipe would move),
    /// return `targetSpace`'s signed offset from it (negative = left, positive =
    /// right). nil if `targetSpace` lives on a different display, so the caller
    /// falls back rather than swiping the wrong display.
    private static func spaceStepDelta(displays: [[String: Any]], from activeSpace: UInt64, to targetSpace: UInt64) -> Int? {
        for display in displays {
            guard let spaceArray = display["Spaces"] as? [Any] else { continue }
            let ids = spaceArray.compactMap { ($0 as? [String: Any]).flatMap(spaceId) }
            guard let currentIndex = ids.firstIndex(of: activeSpace) else { continue }
            guard let targetIndex = ids.firstIndex(of: targetSpace) else { return nil }
            return targetIndex - currentIndex
        }
        return nil
    }

    /// A Space's id from its CGS dictionary. Must match the id space the other
    /// CGS calls use: `CGSCopySpacesForWindows`, `CGSGetActiveSpace`, and
    /// `CGSMoveWindowsToManagedSpace` all speak `ManagedSpaceID`, so prefer that
    /// — keying on "id64" instead made adjacent-Space lookups miss (and the
    /// move-to-Space action silently no-op) on macOS builds where the two ids
    /// differ. Fall back to "id64" for older builds that only carry it.
    static func spaceId(_ dict: [String: Any]) -> UInt64? {
        if let n = dict["ManagedSpaceID"] as? NSNumber { return n.uint64Value }
        if let n = dict["id64"] as? NSNumber { return n.uint64Value }
        return nil
    }

    // MARK: - SkyLight: synthetic Dock-swipe (instant Space switch)

    /// Base horizontal velocity for the synthetic swipe — high enough that the
    /// WindowServer skips the slide animation (InstantSpaceSwitcher's default).
    private static let dockSwipeVelocity = 2000.0

    /// Undocumented CGS gesture event type / field ids, shared with
    /// `SpaceSwipeSuppressor`. (Values from the IOHID/CGS private headers.)
    private enum Swipe {
        static let eventType: UInt32 = 55       // kCGSEventType
        static let hidType: UInt32 = 110        // kCGEventGestureHIDType
        static let motion: UInt32 = 123         // kCGEventGestureSwipeMotion
        static let progress: UInt32 = 124       // kCGEventGestureSwipeProgress
        static let velocityX: UInt32 = 129      // kCGEventGestureSwipeVelocityX
        static let velocityY: UInt32 = 130      // kCGEventGestureSwipeVelocityY
        static let phase: UInt32 = 132          // kCGEventGesturePhase

        static let dockControl: Int64 = 30      // kCGSEventDockControl
        static let dockSwipe: Int64 = 23        // kIOHIDEventTypeDockSwipe
        static let horizontal: Int64 = 1        // kCGGestureMotionHorizontal

        static let phaseBegan: Int64 = 1        // kCGSGesturePhaseBegan
        static let phaseChanged: Int64 = 2      // kCGSGesturePhaseChanged
        static let phaseEnded: Int64 = 4        // kCGSGesturePhaseEnded
    }

    /// Post one complete horizontal Dock-swipe (Began → Changed → Ended) in the
    /// given direction. All three phases are required — a partial sequence
    /// leaves the WindowServer mid-gesture and the switch never commits. The
    /// progress is ±FLT_TRUE_MIN: signed so the direction registers, but far too
    /// small to render any travel.
    private static func postDockSwipe(rightward: Bool, velocity: Double) {
        let tiny = Double(Float.leastNonzeroMagnitude)
        let progress = rightward ? tiny : -tiny
        let vx = rightward ? velocity : -velocity
        for phase in [Swipe.phaseBegan, Swipe.phaseChanged, Swipe.phaseEnded] {
            guard let ev = CGEvent(source: nil) else { return }
            ev.setIntegerValueField(field(Swipe.eventType), value: Swipe.dockControl)
            ev.setIntegerValueField(field(Swipe.hidType), value: Swipe.dockSwipe)
            ev.setIntegerValueField(field(Swipe.phase), value: phase)
            ev.setDoubleValueField(field(Swipe.progress), value: progress)
            ev.setIntegerValueField(field(Swipe.motion), value: Swipe.horizontal)
            ev.setDoubleValueField(field(Swipe.velocityX), value: vx)
            ev.setDoubleValueField(field(Swipe.velocityY), value: vx)
            ev.post(tap: .cgSessionEventTap)
        }
    }

    /// `CGEventField` is a `uint32_t`-backed enum; the gesture field ids aren't
    /// declared cases, so bit-cast the raw value to address them (same trick as
    /// `SpaceSwipeSuppressor`).
    private static func field(_ raw: UInt32) -> CGEventField {
        unsafeBitCast(raw, to: CGEventField.self)
    }

    /// Raise a specific window across Spaces (including a fullscreen window
    /// living on its own Space). The public `kAXRaiseAction` and
    /// `NSRunningApplication.activate()` cannot switch the user to a Space
    /// they're not on; SkyLight's private `_SLPSSetFrontProcessWithOptions` +
    /// `SLPSPostEventRecordTo` synthetic event do.
    ///
    /// Returns true when the front-process call and the raise record dispatched;
    /// the key-window pair is best effort. The caller can then skip the
    /// `NSWorkspace.openApplication` fallback (which would otherwise race and
    /// reset focus to the app's last-active window rather than the one we just
    /// raised).
    @discardableResult
    static func raiseWindow(pid: pid_t, wid: CGWindowID) -> Bool {
        guard wid != 0 else { return false }
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        guard let getPSN = getProcessForPIDFn, getPSN(pid, &psn) == noErr else { return false }
        guard let setFront = setFrontProcFn, let postEvent = postEventFn else { return false }

        // mode 2 = userGenerated — required for the Space switch to occur.
        let setErr = setFront(&psn, wid, 2)

        // Post a synthetic event so the window server promotes our raise
        // request. Without this, fullscreen windows often stay backgrounded.
        var raise = eventRecord(type: 0x0d, flags: 0x80, wid: wid)
        raise[0x20] = 0x02
        let postErr = raise.withUnsafeMutableBufferPointer { postEvent(&psn, $0.baseAddress!) }

        // The raise does not always make the window key; post the click record pair, as yabai and AltTab do.
        // 0x01 then 0x02: the press and release records of a click (yabai window_manager_make_key_window).
        for type: UInt8 in [0x01, 0x02] {
            var record = makeKeyRecord(type: type, wid: wid)
            _ = record.withUnsafeMutableBufferPointer { postEvent(&psn, $0.baseAddress!) }
        }
        return setErr == .success && postErr == .success
    }

    /// SkyLight can read past the declared 0xf8-byte record length.
    static func eventRecord(type: UInt8, flags: UInt8, wid: CGWindowID) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x100)
        bytes[0x04] = 0xf8
        bytes[0x08] = type
        bytes[0x3a] = flags
        withUnsafeBytes(of: wid.littleEndian) { bytes.replaceSubrange(0x3c..<0x40, with: $0) }
        return bytes
    }

    static func makeKeyRecord(type: UInt8, wid: CGWindowID) -> [UInt8] {
        var record = eventRecord(type: type, flags: 0x10, wid: wid)
        // Qt can crash on NaN click coordinates. Keep both the screen- and
        // window-relative points well outside the window and its resize area.
        let offContentPoint = CGPoint(x: 300_000, y: 300_000)
        withUnsafeBytes(of: offContentPoint) { pointBytes in
            record.replaceSubrange(0x10..<0x20, with: pointBytes)
            record.replaceSubrange(0x20..<0x30, with: pointBytes)
        }
        return record
    }
}
