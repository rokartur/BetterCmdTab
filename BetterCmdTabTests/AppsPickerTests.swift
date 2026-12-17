import AppKit
import Testing
@testable import BetterCmdTab

@Suite("Apps picker")
struct AppsPickerTests {
    @Test func includesOnlyWindowedHelpersAlongsideRegularApps() {
        #expect(AppsPickerSheetViewController.includesRunningApp(policy: .regular, hasWindow: false))
        #expect(AppsPickerSheetViewController.includesRunningApp(policy: .accessory, hasWindow: true))
        #expect(!AppsPickerSheetViewController.includesRunningApp(policy: .accessory, hasWindow: false))
        #expect(!AppsPickerSheetViewController.includesRunningApp(policy: .prohibited, hasWindow: true))
    }
}
