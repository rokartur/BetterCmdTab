import CoreGraphics
import Testing

@testable import BetterCmdTab

/// Drive the tap callback locally. Never install a tap or post to the session.
@MainActor
@Suite("Keyboard routing")
struct KeyboardRoutingTests {
    private func key(_ code: CGKeyCode, flags: CGEventFlags = .maskCommand) throws -> CGEvent {
        let event = try #require(CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: true))
        event.flags = flags
        return event
    }

    // Delivery queues one main-thread block per event. Drain those before asserting.
    private func drainEvents(for tap: HotkeyTap) async {
        defer { withExtendedLifetime(tap) {} }
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test func idleTriggersRouteDefaultAndCustomChords() async throws {
        let tap = HotkeyTap()
        var received: [String] = []
        tap.onEvent = { event in
            switch event {
            case .nextApp: received.append("app")
            case .nextWindow: received.append("window")
            default: Issue.record("Unexpected \(event)")
            }
        }
        let tab = try key(48)
        let grave = try key(50)
        #expect(tap.handle(type: .keyDown, event: tab) == nil)
        #expect(tap.handle(type: .keyDown, event: grave) == nil)
        tap.updateConfig(.init(appModifier: .maskControl, appKey: 40, windowModifier: .maskAlternate, windowKey: 38))
        #expect(tap.handle(type: .keyDown, event: tab) != nil)
        let app = try key(40, flags: .maskControl)
        let window = try key(38, flags: .maskAlternate)
        #expect(tap.handle(type: .keyDown, event: app) == nil)
        #expect(tap.handle(type: .keyDown, event: window) == nil)
        await drainEvents(for: tap)
        #expect(received == ["app", "window", "app", "window"])
    }
}
