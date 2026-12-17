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

@Suite("Steam window presentation")
struct SteamWindowPresentationTests {
    @Test func onlySteamHelperUsesParentBranding() {
        #expect(SwitcherRow.isSteamHelper("com.valvesoftware.steam.helper"))
        #expect(!SwitcherRow.isSteamHelper("com.valvesoftware.steam"))
        #expect(!SwitcherRow.isSteamHelper("com.example.helper"))
        #expect(!SwitcherRow.isSteamHelper(nil))
    }
}
