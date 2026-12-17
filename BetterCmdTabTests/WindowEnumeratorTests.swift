import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import BetterCmdTab

@Suite("WindowEnumerator")
struct WindowEnumeratorTests {
    @Test func scanIncludesHighWaterfoxTokenAndRemainsBounded() {
        let ids = WindowEnumerator.bruteForceIDs
        #expect(ids.contains(0))
        #expect(ids.contains(1518))
        #expect(ids.contains(4095))
        #expect(!ids.contains(4096))
    }

    @Test func scanStopsWhenOnlyMemoizedGapsRemain() {
        let expected: Set<CGWindowID> = [10, 20, 30]
        #expect(WindowEnumerator.needsBruteScan(
            isRegularApp: true, expectedCGWindowIDs: expected, coveredWids: [10], knownUncoverable: [30]
        ))
        #expect(!WindowEnumerator.needsBruteScan(
            isRegularApp: true, expectedCGWindowIDs: expected, coveredWids: [10, 20], knownUncoverable: [30]
        ))
    }

    @Test func onlyQuillsNetworkingProxyIsExcluded() {
        let quill = "com.quillmeetings.Quill-desktop"
        #expect(WindowEnumerator.isQuillProxy(title: "Networking Proxy Window", bundleID: quill))
        #expect(!WindowEnumerator.isQuillProxy(title: "Networking Proxy Window", bundleID: "com.example.editor"))
        #expect(!WindowEnumerator.isQuillProxy(title: "Meeting", bundleID: quill))
    }

    @Test("Document tabs preserve titles and fall back to file names only")
    func documentTabTitles() {
        let file = "file:///Users/example/My%20Design.af"
        #expect(WindowEnumerator.tabTitle("Edited", document: file, filename: nil) == "Edited")
        #expect(WindowEnumerator.tabTitle(nil, document: file, filename: nil) == "My Design.af")
        #expect(WindowEnumerator.tabTitle(" ", document: nil, filename: "/tmp/Logo.af") == "Logo.af")
        #expect(WindowEnumerator.tabTitle(nil, document: "https://example.org/private", filename: nil).isEmpty)
    }

    @Test func recoverMissingSpaceWindowOnlyWhileBothIDsAgree() {
        #expect(WindowEnumerator.canRecover(42, expected: [42], covered: [], liveID: 42))
        #expect(!WindowEnumerator.canRecover(42, expected: [], covered: [], liveID: 42))
        #expect(!WindowEnumerator.canRecover(42, expected: [42], covered: [42], liveID: 42))
        #expect(!WindowEnumerator.canRecover(42, expected: [42], covered: [], liveID: 0))
        #expect(!WindowEnumerator.canRecover(42, expected: [42], covered: [], liveID: 43))
    }

    // MARK: - cgWindowBucket

    @Test("layer 0, opaque, large enough -> normal")
    func normalWindow() {
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 200, height: 200) == .normal)
    }

    @Test("Dock-level-and-above overlays -> nonNormalLayer (the notification phantom)")
    func notificationPhantom() {
        // Teams Notification Center "Window": level 20 (Dock); a second helper at 103.
        #expect(WindowEnumerator.cgWindowBucket(layer: 20, alpha: 1.0, width: 200, height: 200) == .nonNormalLayer)
        #expect(WindowEnumerator.cgWindowBucket(layer: 103, alpha: 1.0, width: 200, height: 200) == .nonNormalLayer)
    }

    @Test("floating / modal / utility windows (levels 1-19) stay switchable")
    func keepBandWindows() {
        // "Float on top" document window, modal panel, utility panel — real,
        // user-reachable windows that must NOT be dropped.
        #expect(WindowEnumerator.cgWindowBucket(layer: 3, alpha: 1.0, width: 200, height: 200) == .normal)
        #expect(WindowEnumerator.cgWindowBucket(layer: 8, alpha: 1.0, width: 200, height: 200) == .normal)
        #expect(WindowEnumerator.cgWindowBucket(layer: 19, alpha: 1.0, width: 200, height: 200) == .normal)
    }

    @Test("sub-normal desktop band -> nonNormalLayer")
    func desktopBand() {
        #expect(WindowEnumerator.cgWindowBucket(layer: -1, alpha: 1.0, width: 360, height: 360) == .nonNormalLayer)
    }

    @Test("Dock level is the drop floor; one below stays")
    func dropFloorBoundary() {
        let floor = WindowEnumerator.dockWindowLevel
        #expect(WindowEnumerator.cgWindowBucket(layer: floor, alpha: 1.0, width: 200, height: 200) == .nonNormalLayer)
        #expect(WindowEnumerator.cgWindowBucket(layer: floor - 1, alpha: 1.0, width: 200, height: 200) == .normal)
    }

    @Test("layer 0 but invisible or sub-100px -> excluded")
    func excludedWindow() {
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 0.0, width: 200, height: 200) == .excluded)
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 50, height: 50) == .excluded)
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 200, height: 50) == .excluded)
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 50, height: 200) == .excluded)
    }

    @Test("non-switchable layer takes precedence over alpha/size")
    func layerPrecedence() {
        #expect(WindowEnumerator.cgWindowBucket(layer: 20, alpha: 0.0, width: 50, height: 50) == .nonNormalLayer)
    }

    @Test("missing bounds defaults to large enough -> normal")
    func missingBoundsKept() {
        // snapshotCGWindowMap defaults an absent bounds key to greatestFiniteMagnitude
        // so a window with no bounds is kept (the prior "no bounds -> keep" behavior).
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: .greatestFiniteMagnitude, height: .greatestFiniteMagnitude) == .normal)
    }

    @Test("present-but-empty bounds (0x0) -> excluded")
    func emptyBoundsExcluded() {
        // A bounds dict missing Width/Height yields 0, which the size gate excludes.
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 0, height: 0) == .excluded)
    }

    @Test("Stage Manager: strip-tile sized windows stay normal (#116)")
    func stageManagerKeepsStripTiles() {
        // Measured on macOS 26: an off-stage window is reported at ~83×103.
        // With Stage Manager off that is a junk surface; with it on it is a real
        // user window and must stay in the CG hint / on-screen set.
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 83, height: 103) == .excluded)
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 1.0, width: 83, height: 103, stageManager: true) == .normal)
    }

    @Test("Stage Manager does not re-admit invisible or overlay windows")
    func stageManagerKeepsOtherGates() {
        #expect(WindowEnumerator.cgWindowBucket(layer: 0, alpha: 0.0, width: 83, height: 103, stageManager: true) == .excluded)
        #expect(WindowEnumerator.cgWindowBucket(layer: 20, alpha: 1.0, width: 83, height: 103, stageManager: true) == .nonNormalLayer)
    }

    // MARK: - text input indicator

    @Test("84x77 untitled AXDialog -> small untitled dialog")
    func textInputIndicatorShape() {
        #expect(WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: CGSize(width: 84, height: 77)))
    }

    @Test("titled, standard, >=100pt, zero-sided or unknown-size windows -> not a small untitled dialog")
    func keepOtherWindowShapes() {
        let small = CGSize(width: 84, height: 77)
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "Preview", size: small))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXStandardWindow", title: "", size: small))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: CGSize(width: 83, height: 103)))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: CGSize(width: 100, height: 77)))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: CGSize(width: 84, height: 100)))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: CGSize(width: 0, height: 77)))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: CGSize(width: 84, height: 0)))
        #expect(!WindowEnumerator.isSmallUntitledDialog(subrole: "AXDialog", title: "", size: nil))
    }

    @Test("not main, not modal, AXCloseButton kAXErrorNoValue -> chromeless")
    func chromelessDialog() {
        #expect(WindowEnumerator.isChromelessDialog(values: [false as NSNumber, false as NSNumber, axError(.noValue)]))
    }

    @Test("main, modal, closable or unreadable dialogs -> kept")
    func keepDialogsWithChrome() {
        #expect(!WindowEnumerator.isChromelessDialog(values: [true as NSNumber, false as NSNumber, axError(.noValue)]))
        #expect(!WindowEnumerator.isChromelessDialog(values: [false as NSNumber, true as NSNumber, axError(.noValue)]))
        #expect(!WindowEnumerator.isChromelessDialog(values: [false as NSNumber, false as NSNumber, AXUIElementCreateSystemWide()]))
        #expect(!WindowEnumerator.isChromelessDialog(values: [false as NSNumber, false as NSNumber, axError(.attributeUnsupported)]))
        #expect(!WindowEnumerator.isChromelessDialog(values: [axError(.noValue), false as NSNumber, axError(.noValue)]))
        #expect(!WindowEnumerator.isChromelessDialog(values: [false as NSNumber, false as NSNumber]))
    }

    private func axError(_ error: AXError) -> AXValue {
        var error = error
        return AXValueCreate(.axError, &error)!
    }

    // MARK: - snapshot z-order

    private func entry(wid: Int, layer: Int = 0, onscreen: Bool = true) -> NSDictionary {
        [
            kCGWindowOwnerPID as String: 1,
            kCGWindowNumber as String: wid,
            kCGWindowLayer as String: layer,
            kCGWindowBounds as String: ["Width": 800.0, "Height": 600.0],
            kCGWindowIsOnscreen as String: onscreen,
        ] as NSDictionary
    }

    @Test("z-order follows the on-screen list, not the .optionAll list")
    func zOrderFromOnscreenList() {
        // Measured on macOS 27.2: after window 1 is raised, `.optionAll` still lists
        // creation order while the on-screen list has 1 in front.
        let all = [entry(wid: 4, onscreen: false), entry(wid: 3), entry(wid: 2), entry(wid: 1), entry(wid: 9, layer: 25)]
        let onscreen = [entry(wid: 9, layer: 25), entry(wid: 1), entry(wid: 3), entry(wid: 2)]
        let snapshot = WindowEnumerator.snapshot(all: all, onscreenFrontToBack: onscreen, stageManager: false)
        #expect(snapshot.zOrder(for: 1) == [1, 3, 2])
        #expect(snapshot.ids(for: 1) == [1, 2, 3, 4])
    }
}
