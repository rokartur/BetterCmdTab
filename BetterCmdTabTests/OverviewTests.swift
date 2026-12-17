import Testing
@testable import BetterCmdTab

@Suite struct OverviewTests {
    @Test func searchIsDisplayScopedAndDeduplicatesStickyWindows() {
        let windows = DesktopWindows(order: [5, 4, 3, 2, 1], membership: [5: [90], 4: [7, 9], 3: [9], 2: [7]])
        let matches = windows.results(space: 7, visible: [7, 9], query: "cfe") { id in
            id == 4 ? ("Café", "") : ("Editor", id == 2 ? "Notes" : "Coffee")
        }
        #expect(matches == [4, 3])
        #expect(windows.results(space: 7, visible: [7, 9], query: "  ") { _ in nil } == [4, 2])
        #expect(windows.results(space: 9, visible: [7, 9], query: "") { _ in nil } == [4, 3])
    }

    @Test func tilingRequiresKnownDesktopMembership() {
        let layout = DesktopLayout(display: 1, spaces: [.init(id: 1, isDesktop: true), .init(id: 2, isDesktop: false)], current: 0)
        #expect(layout.allowsTiling(fullscreen: false, membership: [1]))
        #expect(!layout.allowsTiling(fullscreen: true, membership: [1]))
        #expect(!layout.allowsTiling(fullscreen: false, membership: [2]))
        #expect(!layout.allowsTiling(fullscreen: false, membership: [1, 2]))
        #expect(!layout.allowsTiling(fullscreen: false, membership: []))
    }
}
