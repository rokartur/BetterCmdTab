import ApplicationServices
import Testing
@testable import BetterCmdTab

@Suite("Scan of an app too busy to answer Accessibility")
struct BusyAppScanTests {
    private func window(_ id: CGWindowID) -> WindowInfo {
        WindowInfo(ref: AXUIElementCreateSystemWide(), cgWindowID: id, title: "w\(id)", isMinimized: false)
    }

    @Test func keepsOnlyWindowsWindowServerStillLists() {
        let kept = WindowEnumerator.windowsKeptWhileBusy([window(1), window(2), window(3)], expected: [1, 3, 9])
        #expect(kept.map(\.cgWindowID) == [1, 3])
        #expect(WindowEnumerator.windowsKeptWhileBusy([window(1)], expected: []).isEmpty)
    }

    @Test func rescansBackOffThenStop() {
        var schedule = BusyRescanSchedule()
        for delay in BusyRescanSchedule.delays {
            let first = schedule.next(7)
            let whilePending = schedule.next(7)
            let isDue = schedule.fire(7)
            #expect(first == delay)
            #expect(whilePending == nil)
            #expect(isDue)
        }
        let exhausted = schedule.next(7)
        #expect(exhausted == nil)
    }

    @Test func anAnsweredScanCancelsThePendingOneAndRearms() {
        var schedule = BusyRescanSchedule()
        _ = schedule.next(7)
        schedule.reset(7)
        let isDue = schedule.fire(7)
        let rearmed = schedule.next(7)
        #expect(!isDue)
        #expect(rearmed == BusyRescanSchedule.delays[0])
    }
}
