import CoreGraphics
import Testing

@testable import BetterCmdTab

/// Exact-chord matching for idle switcher triggers (issues #49/#73/#79):
/// a chord that merely CONTAINS the trigger modifier must not match.
@Suite("HotkeyTap trigger chord match")
struct HotkeyTapTriggerMatchTests {
    @Test func exactCommandMatches() {
        #expect(HotkeyTap.triggerChordMatches(.maskCommand, configured: .maskCommand))
    }

    @Test func extraShiftTolerated() {
        #expect(HotkeyTap.triggerChordMatches([.maskCommand, .maskShift], configured: .maskCommand))
    }

    @Test func extraOptionControlRejected() {
        // ⌘⌥⌃ + trigger key — issue #79's repro chord.
        #expect(!HotkeyTap.triggerChordMatches(
            [.maskCommand, .maskAlternate, .maskControl], configured: .maskCommand))
        #expect(!HotkeyTap.triggerChordMatches(
            [.maskCommand, .maskAlternate], configured: .maskCommand))
    }

    @Test func systemBitsIgnored() {
        // Raw event.flags carry non-modifier bits (non-coalesced, caps lock);
        // they must not break an otherwise exact match.
        let raw: CGEventFlags = [.maskCommand, .maskNonCoalesced, .maskAlphaShift]
        #expect(HotkeyTap.triggerChordMatches(raw, configured: .maskCommand))
    }

    @Test func shiftInConfiguredChordRequired() {
        // A ⌘⇧ trigger must not fire on bare ⌘.
        #expect(!HotkeyTap.triggerChordMatches(
            .maskCommand, configured: [.maskCommand, .maskShift]))
        #expect(HotkeyTap.triggerChordMatches(
            [.maskCommand, .maskShift], configured: [.maskCommand, .maskShift]))
    }

    @Test func optionTriggerRejectsOtherModifiers() {
        // Per-shortcut ⌥-based trigger: ⌘-chords must not match it.
        #expect(!HotkeyTap.triggerChordMatches(.maskCommand, configured: .maskAlternate))
        #expect(HotkeyTap.triggerChordMatches(.maskAlternate, configured: .maskAlternate))
    }

    // MARK: ISO ⌘` alias — kVK_ISO_Section (10) ↔ kVK_ANSI_Grave (50)

    @Test func isoSectionAliasesGrave() {
        // ISO hardware emitting 10 must match the default ⌘` binding stored as
        // 50, and vice versa (the macOS 10↔50 swap quirk).
        #expect(HotkeyTap.chordKeyMatches(10, 50))
        #expect(HotkeyTap.chordKeyMatches(50, 10))
        #expect(HotkeyTap.chordKeyMatches(10, 10))
        #expect(HotkeyTap.chordKeyMatches(50, 50))
    }

    @Test func nonAliasKeycodesMatchExactly() {
        #expect(HotkeyTap.chordKeyMatches(48, 48))
        #expect(!HotkeyTap.chordKeyMatches(10, 48))
        #expect(!HotkeyTap.chordKeyMatches(49, 50))
    }

    // MARK: Chord modifiers beyond the switch hold (#303)

    @Test func chordModifierHeldIgnoresTheModifierHoldingTheSwitcher() {
        let commandOption: CGEventFlags = [.maskCommand, .maskAlternate]
        #expect(HotkeyTap.chordModifierHeld(.maskAlternate, flags: commandOption, switchHoldModifiers: .maskCommand))
        #expect(!HotkeyTap.chordModifierHeld(.maskAlternate, flags: .maskCommand, switchHoldModifiers: .maskCommand))
        // An ⌥Tab or ⌃Tab switcher keeps bare arrows for navigation and the Quit key from force-quitting.
        #expect(!HotkeyTap.chordModifierHeld(.maskAlternate, flags: .maskAlternate, switchHoldModifiers: .maskAlternate))
        #expect(!HotkeyTap.chordModifierHeld(.maskAlternate, flags: commandOption, switchHoldModifiers: commandOption))
        #expect(!HotkeyTap.chordModifierHeld(.maskControl, flags: .maskControl, switchHoldModifiers: .maskControl))
        #expect(HotkeyTap.chordModifierHeld(.maskControl, flags: [.maskControl, .maskAlternate],
                                            switchHoldModifiers: .maskAlternate))
    }

    // MARK: Letter jump

    @Test func letterJumpTakesABareOrShiftedLetter() {
        #expect(HotkeyTap.letterJumpLetter(for: "k", optionHeld: false, controlHeld: false, reserved: []) == "k")
        #expect(HotkeyTap.letterJumpLetter(for: "K", optionHeld: false, controlHeld: false, reserved: []) == "k")
    }

    @Test func letterJumpLeavesAnotherToolsChordAlone() {
        // ⌃⌥⌘K with a ⌘-held switcher: a remapper layer's Down arrow, not a jump to "k".
        #expect(HotkeyTap.letterJumpLetter(for: "k", optionHeld: true, controlHeld: true, reserved: []) == nil)
        #expect(HotkeyTap.letterJumpLetter(for: "k", optionHeld: true, controlHeld: false, reserved: []) == nil)
        #expect(HotkeyTap.letterJumpLetter(for: "k", optionHeld: false, controlHeld: true, reserved: []) == nil)
    }

    @Test func letterJumpSkipsReservedAndNonLatinKeys() {
        #expect(HotkeyTap.letterJumpLetter(for: "w", optionHeld: false, controlHeld: false, reserved: ["w"]) == nil)
        #expect(HotkeyTap.letterJumpLetter(for: "þ", optionHeld: false, controlHeld: false, reserved: []) == nil)
        #expect(HotkeyTap.letterJumpLetter(for: "5", optionHeld: false, controlHeld: false, reserved: []) == nil)
    }
}
