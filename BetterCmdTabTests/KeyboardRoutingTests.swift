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

extension KeyboardRoutingTests {
    private func openPanel() throws -> HotkeyTap {
        let tap = HotkeyTap()
        let layout = try #require(KeyboardLayout.englishLayoutData())
        tap.setKeyboardLayout(layout, latin: layout)
        tap.setSwitching(true)
        tap.setPanelPresented(true)
        return tap
    }

    @Test func commandHeldRoutesHintAndSlashToPanel() async throws {
        let tap = try openPanel()
        var received: [Character] = []
        tap.onEvent = { event in
            switch event {
            case .letterInput(let letter): received.append(letter)
            case .toggleSearch: received.append("/")
            default: Issue.record("Unexpected \(event)")
            }
        }
        let hint = try key(0)
        let slash = try key(44)
        #expect(tap.handle(type: .keyDown, event: hint) == nil)
        #expect(tap.handle(type: .keyDown, event: slash) == nil)
        await drainEvents(for: tap)
        #expect(received == ["a", "/"])
    }
}

extension KeyboardRoutingTests {
    @Test func arrowAndVimRepeatsStepOncePerKeyDown() async throws {
        let tap = try openPanel()
        tap.setVimNavigationEnabled(true)
        var steps: [Int] = []
        tap.onEvent = { event in
            switch event {
            case .nextRow: steps.append(1)
            case .prevRow: steps.append(-1)
            default: Issue.record("Unexpected \(event)")
            }
        }
        for code: CGKeyCode in [125, 126, 38, 40] { // Down, Up, J, K
            let event = try key(code)
            #expect(tap.handle(type: .keyDown, event: event) == nil)
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 1)
            #expect(tap.handle(type: .keyDown, event: event) == nil)
        }
        await drainEvents(for: tap)
        #expect(steps == [1, 1, -1, -1, 1, 1, -1, -1])
    }
}
