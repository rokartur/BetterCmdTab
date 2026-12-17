import AppKit
import CoreGraphics
import Testing
@testable import BetterCmdTab

@Suite("Quit policy")
struct QuitPolicyTests {
    @Test func finderRequiresOptInAndNeverAllowsForceQuit() {
        let finder = "com.apple.finder"
        #expect(!Activator.allowsQuit(bundleID: finder, force: false, finderQuitEnabled: false))
        #expect(Activator.allowsQuit(bundleID: finder, force: false, finderQuitEnabled: true))
        #expect(!Activator.allowsQuit(bundleID: finder, force: true, finderQuitEnabled: true))
        #expect(!Activator.allowsQuit(bundleID: finder, force: true, finderQuitEnabled: false))
    }

    @Test func otherAppsKeepBothQuitActions() {
        for force in [false, true] {
            #expect(Activator.allowsQuit(bundleID: "com.example.editor", force: force, finderQuitEnabled: false))
            #expect(Activator.allowsQuit(bundleID: nil, force: force, finderQuitEnabled: false))
        }
    }
}

@Suite("Activator window id resolve")
struct ActivatorWindowIDTests {

    @Test("a cached id never asks the target app")
    func cachedIDSkipsLiveResolve() {
        var askedTarget = false
        let wid = Activator.resolvedWindowID(cached: 42) {
            askedTarget = true
            return 7
        }
        #expect(wid == 42)
        #expect(!askedTarget)
    }

    @Test("no cached id falls back to the live resolve")
    func missingCacheResolvesLive() {
        #expect(Activator.resolvedWindowID(cached: 0) { 7 } == 7)
    }
}

@Suite("Activator reopen")
struct ActivatorReopenTests {
    @Test func reopenTargetsRunningPID() {
        let event = Activator.reopenEvent(pid: 1234)
        #expect(event.eventClass == kCoreEventClass)
        #expect(event.eventID == kAEReopenApplication)
        #expect(event.attributeDescriptor(forKeyword: keyAddressAttr) == NSAppleEventDescriptor(processIdentifier: 1234))
    }

    @Test func skipsInnerSteamClient() {
        let inner = URL(fileURLWithPath: "/Library/Application Support/Steam/Steam.AppBundle/Steam")
        let launcher = URL(fileURLWithPath: "/Applications/Steam.app")
        #expect(Activator.launchURL(preferred: inner, alternatives: [inner, launcher]) == launcher)
        #expect(Activator.launchURL(preferred: inner, alternatives: [inner]) == nil)
        #expect(Activator.launchURL(preferred: launcher, alternatives: []) == launcher)
    }
}
