import Testing
@testable import BetterCmdTab

@Suite struct DesktopLayoutTests {
    @Test func focusedDisplayOrderAndWrapping() throws {
        let displays: [[String: Any]] = [
            ["Display Identifier": "other", "Spaces": [["ManagedSpaceID": 3]]],
            ["Display Identifier": "main", "Spaces": [
                ["ManagedSpaceID": 42, "type": 0], ["ManagedSpaceID": 9, "type": 4], ["ManagedSpaceID": 12, "type": 0]
            ]]
        ]
        let layout = try #require(DesktopLayout.resolve(displays, active: 9) { $0 == "main" ? 1 : nil })
        #expect(layout.current == 1)
        #expect(layout.spaces.map(\.id) == [42, 9, 12])
        #expect(layout.spaces.map(\.isDesktop) == [true, false, true])
        #expect(layout.step(0, by: -1) == 2)
        #expect(layout.step(2, by: 1) == 0)
        #expect(DesktopLayout.resolve(displays, active: 99) { _ in 1 } == nil)
    }

    @Test func navigationWithGlobalArrangementChords() {
        #expect(DesktopLayout.arrowStep(keyCode: 123) == -1)
        #expect(DesktopLayout.arrowStep(keyCode: 124) == 1)
        #expect(DesktopLayout.arrowStep(keyCode: 125) == 1)
        #expect(DesktopLayout.arrowStep(keyCode: 126) == -1)
        #expect(DesktopLayout.arrowStep(keyCode: 48) == nil)
    }

    @Test func stickyAndUnknownMembership() {
        let windows = DesktopWindows(order: [4, 2, 1], membership: [4: [7, 9], 2: [9]])
        #expect(windows.windows(on: 7) == [4])
        #expect(windows.windows(on: 9) == [4, 2])
        #expect(windows.windows(on: 12).isEmpty)
    }
}
