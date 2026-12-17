import AppKit
import Carbon.HIToolbox
@preconcurrency import CoreFoundation
import os

/// The instance intentionally straddles the main thread and its private event-
/// tap thread. Every value read on both sides is lock-protected; AppKit/TIS
/// lifecycle state and owner callbacks are main-actor isolated.
final class HotkeyTap: @unchecked Sendable {
    enum Event: Sendable {
        case nextApp
        case prevApp
        /// A bare-Shift or scroll-wheel step, kept apart from the app trigger so
        /// it steps a ⌘` window session instead of handing off to the app list.
        case stepSelection(Int)
        case nextWindow
        case prevWindow
        case nextRow
        case prevRow
        case spatialLeft
        case spatialRight
        case moveWindowLeft
        case moveWindowRight
        case moveWindowUp
        case moveWindowDown
        case tileLeft
        case tileRight
        case tileTop
        case tileBottom
        case tileTopLeft
        case tileTopRight
        case tileBottomLeft
        case tileBottomRight
        case maximizeWindow
        case centerWindow
        /// Restore the window to the frame captured before the last arrange/move
        /// (default ⌃⌘⌫). See `Activator.restoreFrame`.
        case restoreWindowFrame
        case releaseCmd
        case commit
        case escape
        /// A click landed outside the open switcher panel. Dismiss without
        /// committing, leaving the current window focused (the tap swallows the
        /// click so it doesn't activate whatever was under the pointer).
        case dismiss
        /// A left click landed inside the open switcher panel, carrying the
        /// window-local point (bottom-left origin, y-up). The tap swallows the
        /// CGEvent so other session taps and global monitors (EasyMoveResize
        /// and friends, #36) can't steal a modifier-held click as their own
        /// drag gesture, then hands the click back through this channel.
        case panelClick(CGPoint)
        /// The pointer moved with the left button held after a `panelClick`,
        /// carrying the window-local point (issue #247).
        case panelMouseDragged(CGPoint)
        /// The left button went up after a `panelClick`, carrying the
        /// window-local point of the release (issue #247).
        case panelMouseUp(CGPoint)
        case closeWindow
        case minimizeWindow
        case hideApp
        case quitApp
        case forceQuitApp
        case enterTabDrill
        case exitTabDrill
        case tabPrev
        case tabNext
        case commitTab
        case letterInput(Character)
        /// Like `letterInput`, but carrying the raw keycode instead of a resolved
        /// character — emitted by the secure-input Carbon-chord path, which has no
        /// layout context. Translated to a character at dispatch (`handle(_:)`).
        case letterInputKey(UInt32)
        case toggleSearch
        case searchInput(Character)
        /// Keycode-carrying counterpart of `searchInput` (see `letterInputKey`).
        case searchInputKey(UInt32)
        case searchBackspace
        /// ⌘F while the switcher is open: toggle native full screen on the
        /// highlighted row's window.
        case fullscreen
    }

    @MainActor var onEvent: (Event) -> Void = { _ in }

    /// Delivered (on main) for every keyDown while a shortcut recorder is active.
    /// The tap consumes the original event so the system shortcut (e.g. ⌘Tab)
    /// never fires, then hands the captured event to the recorder.
    @MainActor var onRecordingKeyDown: (CGEvent) -> Void = { _ in }

    /// Fired on the MAIN thread when the tap is being disabled repeatedly in a
    /// tight burst (the re-enable storm — see `handle`). The owner tears the tap
    /// down and re-arms it on a backoff (or leaves it down if Accessibility was
    /// revoked). Set by `SwitcherController`.
    @MainActor var onTapDisabledStorm: () -> Void = {}

    @MainActor init() {}

    /// Wraps a CGEvent so it can cross the tap-thread → main hop. CGEvent is a
    /// thread-safe CF reference; the box just silences Sendable checking.
    private final class EventBox: @unchecked Sendable {
        let event: CGEvent
        init(_ event: CGEvent) { self.event = event }
    }

    /// User-configurable trigger. Read on the tap thread per-event, written from
    /// MainActor via `updateConfig` — guarded by a lock like the other tap state.
    /// App- and window-switch can carry independent hold modifiers (the two
    /// recorders are independent), so each has its own modifier mask.
    struct Config {
        var appModifier: CGEventFlags
        /// `nil` when the user cleared the app-switch shortcut — the chord then
        /// matches nothing and the event falls through to the OS (native ⌘Tab).
        var appKey: Int64?
        var windowModifier: CGEventFlags
        /// `nil` when the user cleared the window-switch shortcut. See `appKey`.
        var windowKey: Int64?
    }

    /// The CGEvent-tap lifecycle handles. The tap callback runs on its own
    /// thread and reads `tap`/`auxTap` (the disabled-tap re-enable path in
    /// `handle`), while `uninstall()` nils them from the caller thread (main —
    /// via `reinstallHotkeyTap` on AX re-grant, or `deinit`). `CFRunLoopStop` is
    /// async, so the callback can be mid-`handle` during the tear-down — an
    /// unsynchronized read/write data race. Guard every field with the same
    /// `OSAllocatedUnfairLock` discipline the rest of the cross-thread tap state
    /// uses. Critical sections stay tiny: copy a ref into a local under the lock,
    /// release, then touch CGEvent/CFRunLoop on the local — never hold the lock
    /// across `CFRunLoopRun`/`CFRunLoopStop` or any blocking call. CF ports and
    /// `Thread` are thread-safe reference types, so `TapPorts` is `@unchecked
    /// Sendable` (same rationale and annotation as `EventBox`).
    private struct TapPorts: @unchecked Sendable {
        var tap: CFMachPort?
        var runLoopSource: CFRunLoopSource?
        /// Second tap carrying only the pointer events (scroll + mouse-down) that
        /// the switcher consumes *while open*. Created disabled and toggled by
        /// `setSwitching`, so a closed switcher routes no scroll/click traffic
        /// through this process. See `install()`.
        var auxTap: CFMachPort?
        var auxRunLoopSource: CFRunLoopSource?
        var tapThread: Thread?
        var tapRunLoop: CFRunLoop?
        /// Signalled only after `CFRunLoopRun` returns. Teardown waits on it so
        /// an unretained C refcon cannot outlive this object during deinit.
        var tapThreadFinished: DispatchSemaphore?
    }
    private let ports = OSAllocatedUnfairLock<TapPorts>(initialState: TapPorts())
    private var layoutObserver: NSObjectProtocol?

    /// Storm guard for the tap-disabled re-enable path. An active session tap
    /// whose owning process loses Accessibility trust (or that keeps timing out)
    /// is disabled by the WindowServer; re-enabling it then fails and it is
    /// disabled again, delivering another `tapDisabled` callback. Re-enabling
    /// unconditionally in that callback spins the tap thread in synchronous
    /// WindowServer IPC — and because the WindowServer blocks ALL input on this
    /// active tap until the callback returns, the whole system freezes. So cap
    /// rapid consecutive re-enables (see `handle`): re-enable the first few (a
    /// genuine one-off `tapDisabledByTimeout` recovers immediately), but once a
    /// burst is detected stop re-enabling on the tap thread and hand off to
    /// `onTapDisabledStorm`. Guarded by the same unfair-lock discipline as the
    /// rest of the cross-thread tap state.
    private struct DisableGate {
        var count = 0
        var lastNs: UInt64 = 0
    }
    private let disableGate = OSAllocatedUnfairLock<DisableGate>(initialState: DisableGate())
    /// Max rapid consecutive re-enables before bailing to main-thread recovery.
    private static let maxRapidReenables = 3
    /// Consecutive disables closer together than this count as one burst; a gap
    /// longer than this resets the counter so isolated timeouts always recover.
    private static let disableBurstWindowNs: UInt64 = 1_000_000_000 // 1s

    private let switchingFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// True only while the switcher panel is actually on screen (`phase ==
    /// .visible`). Distinct from `switchingFlag`, which is also true during the
    /// brief, panel-less `.primed` phase. The in-panel action keys
    /// (close/quit/minimize/hide/fullscreen) and letter-jump are gated on THIS
    /// flag: in `.primed` there is no panel to act on, so the controller no-ops
    /// them anyway — but swallowing the keystroke there would still sink
    /// ⌘W/⌘Q/⌘M/⌘H/⌘F (and bare letters) from the focused app. A `.primed`
    /// stranded by a lost reveal/commit would do so *persistently*, which is the
    /// "Cmd+Q/W stop working after a while" failure (issue #16). Gating on a
    /// genuinely-visible panel makes those keys pass straight through whenever no
    /// panel is up, independent of any timer firing. Pushed from main via
    /// `setPanelPresented`.
    private let panelPresentedFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// True iff a panel is on screen AND held open by the trigger modifier (a
    /// held-chord reveal) — false for stay-open / sticky / gesture / scoped opens.
    /// Lets the action-key/letter-jump swallow distinguish a *welded* held-chord
    /// panel (heal it) from a deliberate stay-open panel (where bare keys must keep
    /// routing). Pushed from main via `setModifierHeldPanel`. See the weld self-heal
    /// at the swallow gate below (issue #16).
    private let modifierHeldPanelFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// The trigger's hold-modifier state from the last LIVE event the tap processed
    /// (`event.flags`), as opposed to `CGEventSource.flagsState`, which can latch a
    /// stale ⌘-held lie across a Secure-Event-Input flap (issue #16). The controller's
    /// stranded-panel fast path prefers this under NORMAL input to recover a weld the
    /// lying flagsState hides. Stale while the tap is deaf (secure input), so the
    /// reader is only trusted with secure input OFF. Updated on every keyDown /
    /// flagsChanged; read via `liveTriggerHoldHeld`.
    private let liveTriggerHoldFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Which side's modifier held the last trigger chord, for one-hand hints (#198).
    private let triggerHandFlag = OSAllocatedUnfairLock<KeyboardHand>(initialState: .left)
    private let shiftWasHeld = OSAllocatedUnfairLock<Bool>(initialState: false)
    private let layoutData = OSAllocatedUnfairLock<Data?>(initialState: nil)
    private let latinLayoutData = OSAllocatedUnfairLock<Data?>(initialState: nil)
    /// When true the tap consumes every keyDown (blocking system shortcuts) and
    /// forwards it to `onRecordingKeyDown`. Set while a shortcut recorder is
    /// capturing — required because system-reserved chords like ⌘Tab never reach
    /// an in-app NSEvent monitor, so the recorder must be fed from the tap.
    private let recordingFlag = OSAllocatedUnfairLock<Bool>(initialState: false)

    // macOS stores previous/next input source as symbolic hotkeys 60/61.
    // Read them with the layout, never from the tap thread (#344).
    struct InputSourceShortcut: Sendable {
        let key: Int64
        let modifiers: CGEventFlags

        static func read(_ settings: [String: Any]) -> [Self] {
            ["60", "61"].compactMap { id in
                guard let entry = settings[id] as? [String: Any] else {
                    return Self(key: spaceKey, modifiers: id == "60" ? .maskControl : [.maskControl, .maskAlternate])
                }
                guard entry["enabled"] as? Bool == true,
                      let value = entry["value"] as? [String: Any],
                      let parameters = value["parameters"] as? [Int64], parameters.count == 3,
                      parameters[2] > 0 else { return nil }
                return Self(key: parameters[1], modifiers: CGEventFlags(rawValue: UInt64(parameters[2])))
            }
        }
    }

    private let inputSourceShortcuts = OSAllocatedUnfairLock(initialState: InputSourceShortcut.read([:]))

    /// When true the switcher is in fuzzy-search mode: printable keys (incl.
    /// space and the w/m/h/q action letters) become query text and Delete
    /// becomes backspace, instead of driving navigation/actions.
    private let searchModeFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// True while the switcher is in browser-tab drill-in. Nav keys reroute to
    /// `.tabPrev`/`.tabNext`, Esc exits the drill, Cmd release commits the tab.
    private let tabDrillFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// When true, a mouse-wheel scroll steps the open switcher's selection.
    /// Trackpad / Magic Mouse gesture scrolls (which carry a scroll or
    /// momentum phase) always pass through; phase-less *continuous* wheel
    /// scrolls from driver-smoothed mice accumulate into steps (issue #68).
    private let scrollEnabledFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Running line-delta accumulator for continuous (phase-less) wheel
    /// scrolls plus the uptime of the last accumulated event, so a pause
    /// drops a stale remainder. Only touched while the switcher is open with
    /// scroll-to-switch on — the idle path never reads it.
    private let continuousScrollState =
        OSAllocatedUnfairLock<(acc: Double, lastNs: UInt64)>(initialState: (0, 0))
    /// One selection step per this many accumulated scroll lines. Smooth
    /// wheels report a wheel notch as a burst of continuous line-fraction
    /// deltas totalling a few lines, so this lands near one step per notch.
    private static let continuousScrollStepLines: Double = 3.0
    /// A pause longer than this between continuous scroll events resets the
    /// accumulated remainder, so leftovers never bleed into the next scroll.
    private static let continuousScrollResetNs: UInt64 = 250_000_000 // 250 ms
    /// Flip the scroll-to-switch direction.
    private let scrollReverseFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// When true, a mouse-down outside `switcherFrame` while the switcher is
    /// open dismisses it (the click is swallowed). Off → clicks always pass
    /// through.
    private let clickDismissFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// The open switcher panel's frame in CGEvent global (top-left origin,
    /// y-down) coordinates, so a mouse-down location can be hit-tested on the
    /// tap thread without touching AppKit. `nil` while the panel is hidden.
    /// Published by SwitcherController on present/dismiss and on every relayout.
    private let switcherFrame = OSAllocatedUnfairLock<(primary: CGRect?, mirrors: [CGRect])>(initialState: (nil, []))
    /// True between a swallowed in-panel left mouse-down and its mouse-up, so the tap
    /// swallows exactly the drags and mouse-up whose mouse-down nobody else saw
    /// (whatever `clickOnMouseUp` is set to).
    private let leftDownSwallowed = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// Newest held-button drag point not yet taken by main, see `deliverCoalescedDrag`.
    private let pendingDragPoint = OSAllocatedUnfairLock<CGPoint?>(initialState: nil)
    /// When true, the *initial* trigger chord (⌘Tab / ⌘`) is passed through to
    /// the focused app instead of opening the switcher — the "Ignore shortcuts"
    /// per-app exception. Recomputed on main from the frontmost app and pushed
    /// here; only consulted while the switcher is idle (an already-open switcher
    /// keeps navigating normally).
    private let suppressTriggerFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// When true, the switcher treats h/j/k/l like the bare arrow keys so a
    /// vim user can navigate without leaving the home row. Consulted on the tap
    /// thread, written from main via `setVimNavigationEnabled`. Default off.
    private let vimNavigationFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// When true (the default), tapping Shift on its own while the switcher is
    /// open steps the selection backwards. Turned off (#45) so reverse needs
    /// Shift held with the switch key (⌘⇧Tab) instead — the bare-Shift step in
    /// `flagsChanged` is suppressed; the keyDown ⌘⇧Tab path is unaffected.
    private let shiftTapStepsBackwardFlag = OSAllocatedUnfairLock<Bool>(initialState: true)
    /// Synthesizes auto-repeat for a *held* Shift so it steps backwards
    /// continuously, mirroring a held Tab (a modifier emits no key-repeat
    /// keyDowns, so the cadence is driven here). Armed on the Shift-down
    /// transition, torn down on Shift-up / hold-modifier release / switcher
    /// close. `nil` while idle — no timer exists unless Shift is actively held
    /// with the switcher open.
    private let shiftRepeatTimer = OSAllocatedUnfairLock<DispatchSourceTimer?>(initialState: nil)
    /// Type-to-search: when letter hints are off and fuzzy search is on, every
    /// letter (incl. the reserved action keys w/m/h/q/f) opens/extends the query
    /// instead of firing a panel action, so typing filters the switcher like
    /// Spotlight. Consulted on the tap thread, written from main via
    /// `setTypeToSearchEnabled`. Default off.
    private let typeToSearchFlag = OSAllocatedUnfairLock<Bool>(initialState: false)
    /// User-mapped quick-jump letters that are present as exact one-letter
    /// labels in the currently visible panel. These win over an unmodified
    /// in-panel action on the same key; the controller publishes only letters
    /// that are actually reachable in the current row set.
    private let activeQuickJumpLetters = OSAllocatedUnfairLock<Set<Character>>(initialState: [])
    /// Rebindable in-panel action keys (#5): physical keycode → action. Consulted
    /// in the non-search switching branch before the letter-jump fallback, so a
    /// bound key suppresses letter-jumping (same as the old hardcoded W/M/H/Q).
    /// `.quit` escalates to force-quit when Option is held (preserved behavior).
    /// Pushed from main via `setPanelKeyBindings`, derived from BetterShortcuts.
    enum PanelActionKey { case close, minimize, hide, quit, fullscreen, left, right, up, down }
    /// Populated entirely from BetterShortcuts at launch via
    /// `SwitcherController.pushPanelKeyBindings` (and on every shortcut change) —
    /// BetterShortcuts' `panelClose/Minimize/Hide/Quit` are the single source of
    /// truth, including their defaults. Empty until the first push (which runs
    /// synchronously in `start()` before the tap processes any event).
    private let panelKeyMap = OSAllocatedUnfairLock<[Int64: PanelActionKey]>(initialState: [:])

    /// The two in-panel keys that are *not* plain row actions (#169): opening
    /// type-to-filter search and drilling into the tab strip. They live outside
    /// `panelKeyMap` because they must fire in places that map never reaches —
    /// while already drilled, while already searching, and during the `.primed`
    /// reveal delay before a panel is on screen. `-1` means the user cleared the
    /// recorder, which disables that key (no keycode is ever negative).
    struct SpecialPanelKeys: Sendable, Equatable {
        var search: Int64
        var tabDrill: Int64
    }
    /// Seeded with the shipped ⌘/ and ⌘\ keycodes and overwritten by the launch
    /// `setPanelKeyBindings` push, exactly like `panelKeyMap`.
    private let specialKeys = OSAllocatedUnfairLock<SpecialPanelKeys>(
        initialState: SpecialPanelKeys(search: HotkeyTap.defaultSearchKey,
                                       tabDrill: HotkeyTap.defaultTabDrillKey)
    )
    /// Rebindable window-management chords (#7): packed chord key (see
    /// `wmChordKey`) → the arrange `Event`. Checked in the switching branch
    /// before the plain-arrow handling. Derived from BetterShortcuts' `window*`
    /// bindings via `setWindowMgmtBindings`; empty until the launch push.
    private let windowMgmtMap = OSAllocatedUnfairLock<[Int: Event]>(initialState: [:])

    /// Pack a (keyCode, modifier-bits) chord into a single dictionary key.
    /// `modBits`: control = 1, option = 2, shift = 4 (Command excluded — it's the
    /// switcher's hold key). Shifting by 3 leaves room for the 3 modifier bits.
    static func wmChordKey(keyCode: Int64, modBits: Int) -> Int {
        (Int(keyCode) << 3) | (modBits & 0b111)
    }

    /// GLOBAL window-management chords (#7), used when the switcher is CLOSED.
    /// Unlike `windowMgmtMap` these keep the FULL modifier set — including
    /// Command, which is not implicitly held outside the switcher — so a bare
    /// ⌃← (Mission Control) never triggers a tile. Matched in the tap so the
    /// arrange fires reliably without depending on a registered global Carbon
    /// hot key. Derived from the same BetterShortcuts `window*` bindings via
    /// `setWindowMgmtGlobalBindings`; empty until the launch push.
    private let windowMgmtFullMap = OSAllocatedUnfairLock<[Int: Event]>(initialState: [:])

    /// Pack a full chord (Command included) into a dictionary key.
    /// `modBits`: control = 1, option = 2, shift = 4, command = 8.
    static func wmFullChordKey(keyCode: Int64, modBits: Int) -> Int {
        (Int(keyCode) << 4) | (modBits & 0b1111)
    }

    /// Device-independent modifier bits the idle trigger match compares. Raw
    /// `event.flags` carry extra system bits (non-coalesced, fn, alpha-shift)
    /// that must never affect the comparison.
    static let triggerComparableMask: CGEventFlags = [
        .maskCommand, .maskAlternate, .maskControl, .maskShift,
    ]

    /// Exact-chord match for a trigger keyDown while the switcher is CLOSED.
    /// The event's ⌘⌥⌃⇧ bits must equal the configured modifier exactly,
    /// tolerating Shift as an extra only (Shift reverses the cycle direction,
    /// like the native switcher). The superset `flags.contains` check alone
    /// would also swallow unrelated chords that merely include the trigger
    /// modifier — e.g. ⌘⌥⌃` with a ⌘` window trigger (issue #79).
    static func triggerChordMatches(_ flags: CGEventFlags, configured: CGEventFlags) -> Bool {
        let held = flags.intersection(triggerComparableMask)
        let wanted = configured.intersection(triggerComparableMask)
        return held == wanted || held == wanted.union(.maskShift)
    }

    /// Trigger keycode match tolerating the ISO ⌘` quirk: ISO keyboards report
    /// the key above Tab as kVK_ISO_Section (10) where the binding (and ANSI
    /// hardware) says kVK_ANSI_Grave (50), and macOS swaps the two on some ISO
    /// boards. Both sides normalize 10→50 so the chord fires either way. Only
    /// for chord matching — character translation keeps the raw keycode so
    /// typing § into search stays §.
    static func chordKeyMatches(_ eventKeyCode: Int64, _ boundKeyCode: Int64) -> Bool {
        normalizedChordKeyCode(eventKeyCode) == normalizedChordKeyCode(boundKeyCode)
    }

    /// Vim-nav modifier gate: true when the only device-independent modifiers
    /// down are the held trigger's own hold modifier(s). The panel is held
    /// open by whatever modifier the user recorded — ⌘ for the default ⌘Tab,
    /// but e.g. ⌥ for an ⌥Tab trigger (issue #71) — so that modifier must not
    /// block h/j/k/l, while any modifier beyond it still passes the keystroke
    /// through. With no trigger modifier down (sticky/stay-open panel) this
    /// requires no modifiers at all. Masked so raw system bits (fn,
    /// non-coalesced, alpha-shift) never affect the comparison.
    static func onlyTriggerModifiersHeld(_ flags: CGEventFlags,
                                         heldTriggerModifiers: CGEventFlags) -> Bool {
        flags.intersection(triggerComparableMask)
            == heldTriggerModifiers.intersection(triggerComparableMask)
    }

    /// A modifier counts toward a chord only when it is down and does not hold the
    /// switcher open (#303).
    static func chordModifierHeld(_ modifier: CGEventFlags, flags: CGEventFlags,
                                  switchHoldModifiers: CGEventFlags) -> Bool {
        flags.contains(modifier) && !switchHoldModifiers.contains(modifier)
    }

    /// Pure step accumulator for continuous mouse-wheel scrolls (issue #68).
    /// Driver-smoothed wheels (Logitech Options, many Bluetooth mice) report
    /// a notch as a burst of line-fraction deltas instead of one discrete ±1,
    /// so the tap sums them and emits one step per `threshold` lines, keeping
    /// the remainder for the next event. A direction flip discards the
    /// opposite-sign remainder first so reversing reacts immediately.
    /// Stateless so the tests can exercise it directly.
    static func accumulateContinuousScroll(
        accumulated: Double, delta: Double, threshold: Double
    ) -> (steps: Int, remainder: Double) {
        var acc = accumulated
        if delta != 0, acc != 0, (acc < 0) != (delta < 0) { acc = 0 }
        acc += delta
        let steps = Int((acc / threshold).rounded(.towardZero))
        return (steps, acc - Double(steps) * threshold)
    }

    /// With macOS natural scrolling, rolling the wheel down gives a negative
    /// delta and should advance the selection forward.
    static func scrollStep(delta: Int, reverse: Bool) -> Event {
        .stepSelection((delta < 0) != reverse ? 1 : -1)
    }

    /// Boot floor for the switcher trigger. `Config` can't be empty, so this
    /// mirrors BetterShortcuts' `switchApps`/`switchWindows` defaults (⌘Tab/⌘`);
    /// `SwitcherController.pushHotkeyConfig` overwrites it from BetterShortcuts
    /// at launch and on every change, so BetterShortcuts stays authoritative.
    private let config = OSAllocatedUnfairLock<Config>(
        initialState: Config(appModifier: .maskCommand, appKey: 48, windowModifier: .maskCommand, windowKey: 50)
    )

    private static let escKey: Int64 = 53
    private static let leftArrow: Int64 = 123
    private static let rightArrow: Int64 = 124
    private static let downArrow: Int64 = 125
    private static let upArrow: Int64 = 126
    private static let returnKey: Int64 = 36
    private static let keypadEnterKey: Int64 = 76
    private static let spaceKey: Int64 = 49
    private static let deleteKey: Int64 = 51
    // W/M/H/Q — and, since #169, the search and tab-drill keys — are no longer
    // hardcoded here: they live in the rebindable `panelKeyMap` / `specialKeys`
    // pushed from BetterShortcuts.
    /// kVK_ANSI_Slash / kVK_ANSI_Backslash — the shipped defaults for the search
    /// and tab-drill keys. Kept only to recognise an *unrebound* binding: while a
    /// key still sits on its default keycode the tap also matches it by the
    /// character it reads as (#184), so `/` and `\` work on layouts that park them behind
    /// ⇧/⌥ (issue #141). A rebound key was recorded on the user's own layout, so
    /// its keycode is authoritative and the character fallback would only make
    /// the replaced key keep firing.
    private static let defaultSearchKey: Int64 = 44
    private static let defaultTabDrillKey: Int64 = 42

    /// Letters reserved from letter-jump because they drive an in-panel action.
    /// Recomputed from the live `panelKeyMap` bindings plus the search and
    /// tab-drill keys, each read as its jump letter — so it tracks
    /// whatever the user assigns in the in-panel keys section instead of a
    /// hardcoded W/M/H/Q. The same set is mirrored to `RowLabels` via
    /// `onReservedLettersChanged` so hint generation and letter-jump stay in
    /// agreement. Read on the tap thread, written on main / the layout-change
    /// observer. Defaults to the shipped bindings (w/m/h/q) + f until the
    /// first push.
    private let reservedLetters = OSAllocatedUnfairLock<Set<Character>>(
        initialState: ["w", "m", "h", "q", "f"]
    )

    /// Fired (on the caller's thread — currently always main) whenever the
    /// reserved-letter set is recomputed, so `SwitcherController` can mirror it
    /// into `RowLabels`. Set before the first `setPanelKeyBindings` push.
    @MainActor var onReservedLettersChanged: ((Set<Character>) -> Void)?

    @MainActor
    func install() -> Bool {
        // Idempotent: if a tap is already live, do NOT overwrite the port/thread
        // handles — that would orphan the existing tap and its run-loop thread (a
        // leaked, still-ENABLED session tap = the exact freeze/double-delivery
        // class this type exists to prevent). A stale `scheduleHotkeyTapRetry`
        // firing after a re-arm hits this and no-ops. Re-arm paths call
        // `uninstall()` first, so they still get a fresh tap. Return `true`
        // because a live tap is the success postcondition the callers want.
        if ports.withLock({ $0.tap }) != nil { return true }
        // Always-on tap: only the events we must catch from idle — the trigger
        // chord (keyDown) and modifier tracking (flagsChanged). Keeping this
        // mask minimal means a closed switcher's only system-wide event traffic
        // is the keystrokes/modifiers we genuinely have to inspect.
        let keyMask: CGEventMask =
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.flagsChanged.rawValue)
        // Pointer events (scroll-to-switch + click-outside-to-dismiss) are only
        // consumed while the switcher is OPEN. They live on a second tap that
        // `setSwitching` enables on open and disables on dismiss — so while the
        // switcher is closed (i.e. almost always) high-frequency scroll and
        // trackpad-momentum events are not routed through this process at all.
        let pointerMask: CGEventMask =
            (1 << CGEventType.scrollWheel.rawValue) |
            (1 << CGEventType.leftMouseDown.rawValue) |
            (1 << CGEventType.leftMouseDragged.rawValue) |
            (1 << CGEventType.leftMouseUp.rawValue) |
            (1 << CGEventType.rightMouseDown.rawValue) |
            (1 << CGEventType.otherMouseDown.rawValue)

        // Fresh tap → fresh storm counter, so a re-arm after a prior storm (or
        // after an Accessibility re-grant) starts with a clean re-enable budget.
        disableGate.withLock { $0 = DisableGate() }

        // Under a debugger an ACTIVE (`.defaultTap`) session tap can HARD-freeze
        // the WindowServer (see `DebuggerCheck`): LLDB can suspend this callback
        // thread (a breakpoint, a caught signal, or the instant Accessibility is
        // revoked) and the WindowServer then blocks ALL input forever, with no way
        // to reach Xcode's Stop button — a hard reboot. While debugging, fall back
        // to a non-blocking `.listenOnly` tap: it can't swallow events, but it
        // can't freeze the machine either. Native ⌘Tab is still suppressed via the
        // symbolic-hotkey API and panel nav still works. Production builds (no
        // debugger) keep the active tap and full suppression.
        let tapOptions: CGEventTapOptions = DebuggerCheck.isAttached ? .listenOnly : .defaultTap
        if DebuggerCheck.isAttached {
            Log.hotkey.warning("Debugger attached — CGEvent taps created .listenOnly (no event suppression) to avoid a WindowServer freeze")
        }

        let opaqueSelf = Unmanaged.passUnretained(self).toOpaque()

        let callback: CGEventTapCallBack = { _, type, cgEvent, refcon in
            guard let refcon else { return Unmanaged.passUnretained(cgEvent) }
            let me = Unmanaged<HotkeyTap>.fromOpaque(refcon).takeUnretainedValue()
            return me.handle(type: type, event: cgEvent)
        }

        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            // Last in line so listen-only taps (KeyCastr, #139) see ⌘Tab before we swallow it.
            place: .tailAppendEventTap,
            options: tapOptions,
            eventsOfInterest: keyMask,
            callback: callback,
            userInfo: opaqueSelf
        ) else {
            return false
        }

        let src = CFMachPortCreateRunLoopSource(nil, port, 0)
        // Publish tap/source before starting the worker so the callback's
        // re-enable path sees them on first dispatch. Lock only around the
        // assignment; `tapEnable` runs on the local `port` outside the lock.
        ports.withLock {
            $0.tap = port
            $0.runLoopSource = src
        }
        CGEvent.tapEnable(tap: port, enable: true)

        // The pointer tap shares the same callback (`handle` dispatches by
        // type). Created disabled; toggled with the switcher's open state. A
        // failure here only loses scroll/click features, not core switching.
        var auxSrc: CFRunLoopSource?
        if let auxPort = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: tapOptions,
            eventsOfInterest: pointerMask,
            callback: callback,
            userInfo: opaqueSelf
        ) {
            let s = CFMachPortCreateRunLoopSource(nil, auxPort, 0)
            ports.withLock {
                $0.auxTap = auxPort
                $0.auxRunLoopSource = s
            }
            auxSrc = s
            CGEvent.tapEnable(tap: auxPort, enable: false)
        } else {
            Log.hotkey.warning("Pointer event tap creation failed; scroll-to-switch and click-outside-dismiss inactive")
        }
        let capturedAuxSrc = auxSrc

        // Run the tap on a dedicated thread. The main run loop stalls during
        // startup (per-app AX observer install, cache warmup, prewarm) and
        // every other point where AX timeouts hold the main thread. When the
        // tap callback fails to drain within ~1s, the kernel watchdog disables
        // the tap and the user's keystroke is dropped — exactly what produced
        // the "first Cmd+Tab after launch does nothing" symptom. A private
        // run loop on a userInteractive thread isolates the tap from any
        // main-thread work and keeps Cmd+Tab responsive immediately.
        let started = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        ports.withLock { $0.tapThreadFinished = finished }
        let thread = Thread { [weak self] in
            defer { finished.signal() }
            let loop = CFRunLoopGetCurrent()!
            CFRunLoopAddSource(loop, src, .commonModes)
            if let capturedAuxSrc { CFRunLoopAddSource(loop, capturedAuxSrc, .commonModes) }
            self?.ports.withLock { $0.tapRunLoop = loop }
            // Signal readiness from a block executed *inside* the run-loop
            // invocation. Signalling immediately before `CFRunLoopRun()` leaves
            // a stop-before-run gap: uninstall could call `CFRunLoopStop`, then
            // wait forever while the worker entered a fresh, unstopped run.
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
                started.signal()
            }
            CFRunLoopRun()
        }
        thread.name = "pro.bettercmdtab.HotkeyTap"
        thread.qualityOfService = .userInteractive
        thread.start()
        started.wait()
        // `withLockUnchecked`: the closure captures the non-Sendable `Thread`,
        // which the `@Sendable`-bodied `withLock` would warn on (and reject in
        // Swift 6). The store is still serialized by the same lock.
        ports.withLockUnchecked { $0.tapThread = thread }

        loadKeyboardLayout()
        let nc = DistributedNotificationCenter.default()
        let name = Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String)
        layoutObserver = nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadKeyboardLayout() }
        }
        return true
    }

    @MainActor
    func uninstall() {
        // Snapshot the handles under the lock, then nil them out in the SAME
        // critical section so the callback thread never observes a torn state.
        // Every CGEvent/CFRunLoop call below runs on the locals outside the lock
        // — `CFRunLoopStop` is async and must never be held across the lock.
        // `TapPorts` is `@unchecked Sendable`, so the checked `withLock` accepts
        // returning the snapshot.
        let snapshot = ports.withLock { current -> TapPorts in
            let copy = current
            current = TapPorts()
            return copy
        }
        if let tap = snapshot.tap {
            CGEvent.tapEnable(tap: tap, enable: false)
        }
        if let auxTap = snapshot.auxTap {
            CGEvent.tapEnable(tap: auxTap, enable: false)
        }
        if let loop = snapshot.tapRunLoop {
            if let runLoopSource = snapshot.runLoopSource {
                CFRunLoopRemoveSource(loop, runLoopSource, .commonModes)
            }
            if let auxRunLoopSource = snapshot.auxRunLoopSource {
                CFRunLoopRemoveSource(loop, auxRunLoopSource, .commonModes)
            }
            CFRunLoopStop(loop)
        }
        // `CFRunLoopStop` is asynchronous. The CG callback's C refcon is an
        // unretained self pointer, so deinit must not return while a callback can
        // still be executing on the tap thread. The startup handshake above
        // proves the loop is already inside CFRunLoopRun before install returns,
        // and no callback synchronously waits on main, so this join cannot hit a
        // stop-before-run deadlock.
        if let thread = snapshot.tapThread,
           thread !== Thread.current,
           let finished = snapshot.tapThreadFinished {
            finished.wait()
        }
        if let obs = layoutObserver {
            DistributedNotificationCenter.default().removeObserver(obs)
            layoutObserver = nil
        }
        // A repeating timer never auto-cancels — tear it down so it can't keep
        // firing into a torn-down tap after uninstall/deinit.
        stopShiftRepeat()
    }

    deinit {
        MainActor.assumeIsolated { uninstall() }
    }

    /// Set by SwitcherController when phase transitions. Read by the tap
    /// callback from arbitrary thread context — `OSAllocatedUnfairLock` makes
    /// the access safe without needing `MainActor.assumeIsolated`.
    func setSwitching(_ value: Bool) {
        switchingFlag.withLock { $0 = value }
        if !value {
            // Closing the switcher (commit, Esc, click-outside, app deactivation)
            // must always kill a lingering held-Shift backward repeat — catch-all
            // for any close path the tap-thread stop signals don't observe.
            stopShiftRepeat()
            // Closing also drops any partially-accumulated continuous scroll so a
            // leftover fraction can't leak a step into the next open.
            continuousScrollState.withLock { $0 = (0, 0) }
            // The pointer tap goes off with the switcher, so a pending mouse-up may never arrive.
            leftDownSwallowed.withLock { $0 = false }
        }
        // The pointer tap is only needed while the switcher is open; keep it
        // live exactly for that window so idle scroll/click traffic never
        // enters this process. Safe to call from main: `tapEnable` just toggles
        // a flag in the WindowServer for the mach port.
        let auxTap = ports.withLockUnchecked { $0.auxTap }
        if let auxTap {
            CGEvent.tapEnable(tap: auxTap, enable: value)
        }
    }

    /// Mirror `phase == .visible` onto the tap. Read by the in-panel action-key
    /// and letter-jump branches so they only swallow a keystroke when a panel is
    /// actually on screen (see `panelPresentedFlag`). Safe to call from main.
    func setPanelPresented(_ value: Bool) {
        panelPresentedFlag.withLock { $0 = value }
    }

    /// Mirror "panel is on screen AND held open by the trigger modifier" onto the
    /// tap. Drives the weld self-heal at the swallow gate (issue #16). Safe to call
    /// from main; pushed from `syncVisibleReleaseBackstop`'s single chokepoint.
    func setModifierHeldPanel(_ value: Bool) {
        modifierHeldPanelFlag.withLock { $0 = value }
    }

    /// The trigger's hold-modifier state from the last live event the tap saw.
    /// Truthful under normal input (the tap sees real events); stale while the tap
    /// is deaf under secure input — so callers must gate on secure input being off.
    /// See `liveTriggerHoldFlag` (issue #16). Safe to call from main.
    func liveTriggerHoldHeld() -> Bool {
        liveTriggerHoldFlag.withLock { $0 }
    }

    /// The side of the keyboard whose modifier held the last trigger chord the tap saw.
    func triggerHand() -> KeyboardHand {
        triggerHandFlag.withLock { $0 }
    }

    static func hand(holding flags: CGEventFlags) -> KeyboardHand {
        let rightModifierBits = UInt64(NX_DEVICERCMDKEYMASK | NX_DEVICERALTKEYMASK | NX_DEVICERCTLKEYMASK)
        return flags.rawValue & rightModifierBits != 0 ? .right : .left
    }

    /// Enter/leave recording mode. While recording, keyDowns are consumed and
    /// forwarded to `onRecordingKeyDown` instead of driving the switcher.
    func setRecording(_ value: Bool) {
        recordingFlag.withLock { $0 = value }
    }

    /// Enter/leave fuzzy-search mode. Read by the tap callback to reroute
    /// printable keystrokes into the search query.
    func setSearchMode(_ value: Bool) {
        searchModeFlag.withLock { $0 = value }
    }

    /// Enter/leave browser tab drill-in. Read by the tap callback to reroute
    /// nav keys to `.tabPrev`/`.tabNext` and commit on modifier release.
    func setTabDrillActive(_ value: Bool) {
        tabDrillFlag.withLock { $0 = value }
    }

    /// Enable/disable stepping the open switcher with a mouse scroll wheel.
    func setScrollEnabled(_ value: Bool) {
        scrollEnabledFlag.withLock { $0 = value }
    }

    /// Flip the scroll-to-switch direction.
    func setScrollReverse(_ value: Bool) {
        scrollReverseFlag.withLock { $0 = value }
    }

    /// Enable/disable click-outside-to-dismiss for the open switcher.
    func setClickOutsideDismiss(_ value: Bool) {
        clickDismissFlag.withLock { $0 = value }
    }

    /// Enable/disable stepping backwards when Shift is tapped on its own while
    /// the switcher is open (#45). Pushed from main when the preference changes.
    func setShiftTapStepsBackward(_ value: Bool) {
        shiftTapStepsBackwardFlag.withLock { $0 = value }
        if !value { stopShiftRepeat() }
    }

    /// The user's keyboard repeat cadence (System Settings → Keyboard: "Delay
    /// Until Repeat" / "Key Repeat"), so a held Shift and a held Carbon chord step
    /// at the same pace as a held Tab. Both are stored as 1/60 s ticks in the global domain.
    static func keyRepeatCadence() -> (initial: Double, interval: Double)? {
        let d = UserDefaults.standard
        return Self.repeatCadence(
            initialTicks: (d.object(forKey: "InitialKeyRepeat") as? Double) ?? 0,
            repeatTicks: (d.object(forKey: "KeyRepeat") as? Double) ?? 0
        )
    }

    /// Pure 1/60 s-tick → seconds conversion for the held-Shift repeat. Absent
    /// (`0`) values fall back to the macOS defaults; a huge `repeatTicks` is the
    /// system-wide "Off" state, so it returns `nil` (a hold is then one step).
    /// Both outputs are clamped so a misconfigured global value can't spin a
    /// runaway timer. Static and pure so the tests can exercise it directly.
    static func repeatCadence(initialTicks: Double, repeatTicks: Double) -> (initial: Double, interval: Double)? {
        if repeatTicks >= 300 { return nil }
        let initial = initialTicks > 0 ? initialTicks / 60.0 : 25.0 / 60.0
        let interval = repeatTicks > 0 ? repeatTicks / 60.0 : 6.0 / 60.0
        return (max(0.05, initial), max(0.02, interval))
    }

    /// Arm the held-Shift backward auto-repeat. The caller delivers the
    /// immediate first `.stepSelection(-1)` (so a quick tap is exactly one step); this
    /// schedules the repeats that follow once the hold passes the initial delay.
    /// Each tick re-checks live state so the repeat self-stops the instant the
    /// switcher leaves the bare-Shift-steps-back situation, even if an explicit
    /// stop signal is missed.
    private func startShiftRepeat() {
        guard let cadence = Self.keyRepeatCadence() else { return }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInteractive))
        timer.schedule(deadline: .now() + cadence.initial, repeating: cadence.interval)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            guard self.isSwitchingNow(), !self.isSearchingNow(),
                  !self.tabDrillFlag.withLock({ $0 }),
                  self.shiftTapStepsBackwardFlag.withLock({ $0 }) else {
                self.stopShiftRepeat(); return
            }
            self.deliver(.stepSelection(-1))
        }
        shiftRepeatTimer.withLock { existing in
            existing?.cancel()
            existing = timer
            timer.resume()
        }
    }

    /// Cancel the held-Shift backward auto-repeat if running. Idempotent and
    /// safe from any thread (the tap thread, main, or the timer's own handler).
    private func stopShiftRepeat() {
        let timer = shiftRepeatTimer.withLock { current -> DispatchSourceTimer? in
            let t = current
            current = nil
            return t
        }
        timer?.cancel()
    }

    /// Suppress (pass through) the initial trigger chord for the frontmost app —
    /// the "Ignore shortcuts" exception. Pushed from main on frontmost-app and
    /// active-Space changes.
    func setSuppressTrigger(_ value: Bool) {
        suppressTriggerFlag.withLock { $0 = value }
    }

    /// Enable h/j/k/l vim-style navigation while the switcher is open. Pushed
    /// from main when the preference changes.
    @MainActor
    func setVimNavigationEnabled(_ value: Bool) {
        vimNavigationFlag.withLock { $0 = value }
        // The reserved-letter set depends on the vim flag (h/j/k/l are reserved
        // from hint generation while vim nav is on), so recompute and re-push to
        // RowLabels on every toggle — not only on binding/layout changes.
        recomputeReservedLetters()
    }

    /// Enable/disable type-to-search routing (letter hints off + fuzzy on).
    /// Consulted on the tap thread; written from main wherever `SwitcherController` sets
    /// `effective` (hints can be a per-shortcut override) and when fuzzy search changes.
    func setTypeToSearchEnabled(_ value: Bool) {
        typeToSearchFlag.withLock { $0 = value }
    }

    func setActiveQuickJumpLetters(_ letters: Set<Character>) {
        activeQuickJumpLetters.withLock { $0 = letters }
    }

    /// Pure precedence rule for a custom quick jump that shares a key with an
    /// in-panel action. Option/Control preserve modified actions; Shift only
    /// changes case and therefore still jumps.
    static func prioritizedQuickJumpLetter(
        for typed: Character?,
        activeLetters: Set<Character>,
        optionHeld: Bool,
        controlHeld: Bool
    ) -> Character? {
        guard !optionHeld, !controlHeld, let typed else { return nil }
        let lower = Character(typed.lowercased())
        guard lower.isASCII, lower.isLetter, activeLetters.contains(lower) else { return nil }
        return lower
    }

    /// Pure: the character a key should feed into type-to-search, or `nil` if
    /// it can't open a query. Unlike letter-jump this deliberately does NOT
    /// exclude the reserved action letters (w/m/h/q/f) — in type-to-search mode
    /// every letter must reach the query, so typing e.g. "whatsapp" or "figma"
    /// filters instead of closing/minimizing the highlighted item. Letters in
    /// any script (ż, é, ü…) and digits ("1Password") open the query too,
    /// matching what the search branch accepts once search mode is active;
    /// everything else (space, \, /, arrows…) keeps its panel meaning.
    /// Stateless so the tests can exercise it directly.
    static func typeToSearchLetter(for character: Character) -> Character? {
        if character.isLetter { return Character(character.lowercased()) }
        if character.isNumber { return character }
        return nil
    }

    /// Pure: the letter a key jumps to, or `nil` when the keystroke is not a jump
    /// and passes through. ⌃ or ⌥ beyond the switcher's own hold modifier makes it
    /// another tool's chord, such as a remapper layer that turns the letter into an
    /// arrow key; swallowing it here would keep that tool from ever seeing it.
    /// `reserved` is read last, and only for an a-z letter: the tap passes a lock read.
    static func letterJumpLetter(
        for typed: Character, optionHeld: Bool, controlHeld: Bool,
        reserved: @autoclosure () -> Set<Character>
    ) -> Character? {
        guard !optionHeld, !controlHeld else { return nil }
        let lower = Character(typed.lowercased())
        guard lower.isLetter, let ascii = lower.asciiValue, ascii >= 0x61, ascii <= 0x7A,
              !reserved().contains(lower) else { return nil }
        return lower
    }

    /// Pure mapping from a typed character to the corresponding nav `Event`,
    /// matching the bare arrow keys (h↔←, l↔→, k↔↑, j↔↓). Returns `nil` for
    /// any non-vim character so the caller can fall back to the existing
    /// panel-action / letter-jump branches. Stateless and `nonisolated` so the
    /// tests can exercise it directly.
    static func vimNavigationEvent(for character: Character) -> Event? {
        switch character {
        case "h": return .spatialLeft
        case "l": return .spatialRight
        case "k": return .prevRow
        case "j": return .nextRow
        default:  return nil
        }
    }

    /// A drill steps its strip or shelf, so the move keys step the drill.
    static func panelActionEvent(_ action: PanelActionKey, optionHeld: Bool, drilled: Bool) -> Event {
        switch action {
        case .close: .closeWindow
        case .minimize: .minimizeWindow
        case .hide: .hideApp
        case .quit: optionHeld ? .forceQuitApp : .quitApp
        case .fullscreen: .fullscreen
        case .left: drilled ? .tabPrev : .spatialLeft
        case .right: drilled ? .tabNext : .spatialRight
        case .up: drilled ? .tabPrev : .prevRow
        case .down: drilled ? .tabNext : .nextRow
        }
    }

    /// Navigation steps that keep stepping while their key is held. Carbon hot keys
    /// (the Secure Event Input path) fire once per press, so `CarbonHotkeyTrigger`
    /// repeats these itself (#291); commit, close, quit and the rest fire once.
    static func repeatsWhileHeld(_ event: Event) -> Bool {
        switch event {
        case .nextRow, .prevRow, .spatialLeft, .spatialRight, .tabNext, .tabPrev,
             .nextApp, .prevApp, .nextWindow, .prevWindow:
            true
        default:
            false
        }
    }

    /// The home-row motion keys vim navigation claims (h/j/k/l). While vim nav is
    /// on these are reserved from letter-jump hint generation so a shown hint is
    /// always typeable — otherwise `RowLabels` could hand out a `j`/`k`/`l` hint
    /// that the tap silently consumes as motion before the letter-jump branch.
    static let vimNavigationLetters: Set<Character> = ["h", "j", "k", "l"]

    /// Pure: the reserved-letter set `RowLabels` and letter-jump consult, given
    /// the action-key letters bound in-panel and whether vim navigation is on.
    /// Kept separate from the layout-dependent keycode translation in
    /// `recomputeReservedLetters` so the union rule stays unit-testable.
    static func reservedSet(boundLetters: Set<Character>, vimEnabled: Bool) -> Set<Character> {
        vimEnabled ? boundLetters.union(vimNavigationLetters) : boundLetters
    }

    /// Publish the open switcher panel's frame in CGEvent global (top-left
    /// origin, y-down) coordinates, or `nil` once it's hidden. Read by the tap
    /// callback to hit-test outside clicks.
    func setSwitcherFrame(_ frame: CGRect?, mirrors: [CGRect] = []) {
        switcherFrame.withLock { $0 = (frame, mirrors) }
    }

    /// A drag outside every panel still needs a local point for the release handler.
    /// The primary frame maps it outside the shared layout.
    func panelFrame(at point: CGPoint) -> CGRect? {
        switcherFrame.withLock { frames in
            frames.mirrors.first { $0.contains(point) } ?? frames.primary
        }
    }

    /// Pure: the window-local point (AppKit, bottom-left origin, y-up) for a
    /// click at `location` inside the panel frame `frame`, both in CGEvent
    /// global coordinates (top-left origin, y-down). Because both inputs share
    /// the same space, the primary-display height cancels out of the y flip —
    /// no screen lookup, multi-display safe. Stateless so the tests can
    /// exercise it directly.
    static func windowPoint(forClick location: CGPoint, inPanelFrame frame: CGRect) -> CGPoint {
        CGPoint(x: location.x - frame.minX, y: frame.maxY - location.y)
    }

    /// Apply user-chosen modifiers + trigger keys. Safe to call any time; the
    /// tap callback reads the new value on its next event.
    func updateConfig(_ newConfig: Config) {
        config.withLock { $0 = newConfig }
    }

    /// Replace the rebindable in-panel action-key map (keycode → action) and the
    /// search / tab-drill keycodes. Pushed from main on launch and on every
    /// preference change; read on the tap thread.
    @MainActor
    func setPanelKeyBindings(_ map: [Int64: PanelActionKey], special: SpecialPanelKeys) {
        panelKeyMap.withLock { $0 = map }
        specialKeys.withLock { $0 = special }
        recomputeReservedLetters()
    }

    /// Re-derive the reserved-letter set from the current bindings (each bound
    /// keycode — close/minimize/hide/quit/full-screen plus search and tab-drill —
    /// read as its jump letter, see `jumpCharacter(keyCode:)`), then store it and notify
    /// `onReservedLettersChanged`. Called on every binding push and whenever the
    /// keyboard layout changes, so reserved letters always match what the user
    /// actually assigned. On US the defaults read as `/` and `\`, which are not letters
    /// and so reserve nothing; a search key that reads as a letter (bound to one, or
    /// Dvorak's z) reserves it, so hint generation never hands out a letter the tap eats.
    @MainActor
    private func recomputeReservedLetters() {
        let map = panelKeyMap.withLock { $0 }
        let special = specialKeys.withLock { $0 }
        var collected: Set<Character> = []
        for keyCode in map.keys + [special.search, special.tabDrill] where keyCode >= 0 {
            guard let ch = jumpCharacter(keyCode: keyCode) else { continue }
            let lower = Character(ch.lowercased())
            if lower.isLetter { collected.insert(lower) }
        }
        let letters = Self.reservedSet(
            boundLetters: collected,
            vimEnabled: vimNavigationFlag.withLock { $0 }
        )
        reservedLetters.withLock { $0 = letters }
        onReservedLettersChanged?(letters)
    }

    /// Replace the rebindable window-management chord map (packed chord → Event).
    /// Pushed from main on launch and on every preference change.
    func setWindowMgmtBindings(_ map: [Int: Event]) {
        windowMgmtMap.withLock { $0 = map }
    }

    /// Replace the GLOBAL (switcher-closed) full-chord window-management map.
    /// Pushed from main whenever the bindings change; empty leaves the default.
    func setWindowMgmtGlobalBindings(_ map: [Int: Event]) {
        windowMgmtFullMap.withLock { $0 = map }
    }

    private func isSwitchingNow() -> Bool {
        switchingFlag.withLock { $0 }
    }

    private func isPanelPresented() -> Bool {
        panelPresentedFlag.withLock { $0 }
    }

    private func isSearchingNow() -> Bool {
        searchModeFlag.withLock { $0 }
    }

    func setInputSourceShortcuts(_ shortcuts: [InputSourceShortcut]) {
        inputSourceShortcuts.withLock { $0 = shortcuts }
    }

    @MainActor
    func loadKeyboardLayout() {
        let settings = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString,
                                                 "com.apple.symbolichotkeys" as CFString) as? [String: Any]
        setInputSourceShortcuts(InputSourceShortcut.read(settings ?? [:]))
        // Failure branches are logged inside currentOrFallbackLayoutData();
        // keep the previous cache (possibly nil) rather than clearing it.
        guard let data = KeyboardLayout.currentOrFallbackLayoutData() else { return }
        setKeyboardLayout(data, latin: KeyboardLayout.asciiCapableLayoutData())
    }

    @MainActor
    func setKeyboardLayout(_ data: Data, latin: Data?) {
        layoutData.withLock { $0 = data }
        latinLayoutData.withLock { $0 = latin }
        // Reserved letters are layout-dependent (a bound keycode maps to a
        // different letter per layout) — re-derive them on every layout change.
        recomputeReservedLetters()
    }

    /// The Carbon modifier-key state `UCKeyTranslate` expects: the high byte of
    /// the Carbon `EventModifiers` bits. Pure so tests can pin the bit layout.
    static func carbonModifierKeyState(shift: Bool, option: Bool) -> UInt32 {
        (UInt32(shift ? shiftKey : 0) | UInt32(option ? optionKey : 0)) >> 8
    }

    /// `shift`/`option` mirror the physically held modifiers, so a chord
    /// resolves to the character it actually types — required for layouts where
    /// `/` or `\` need a modifier (French AZERTY `/` is ⇧:, issue #141).
    /// `keyCode` is taken as the raw `Int64` a CGEvent carries (or a stored
    /// binding's), not as a `UInt16`: any process holding Accessibility can post
    /// a synthetic event with an out-of-range keycode, and this runs on the tap
    /// thread on every keystroke. Narrowing here makes that a `nil` instead of a
    /// trap that would take the app down mid-⌘Tab. `latin` reads the ASCII-capable
    /// layout instead of the active one (#184).
    private func translate(keyCode: Int64, shift: Bool = false, option: Bool = false, latin: Bool = false) -> Character? {
        guard let virtualKey = UInt16(exactly: keyCode) else { return nil }
        let snapshot = (latin ? latinLayoutData : layoutData).withLock { $0 }
        guard let data = snapshot else { return nil }
        return data.withUnsafeBytes { raw -> Character? in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return nil }
            var deadKeyState: UInt32 = 0
            let maxLen = 4
            var chars = [UniChar](repeating: 0, count: maxLen)
            var actualLen = 0
            let status = UCKeyTranslate(
                base,
                virtualKey,
                UInt16(kUCKeyActionDown),
                Self.carbonModifierKeyState(shift: shift, option: option),
                UInt32(LMGetKbdType()),
                UInt32(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                maxLen,
                &actualLen,
                &chars
            )
            guard status == noErr, actualLen > 0 else { return nil }
            guard let scalar = Unicode.Scalar(chars[0]) else { return nil }
            return Character(scalar)
        }
    }

    /// `translate(keyCode:)` as a jump reads it, see `KeyboardLayout.jumpCharacter(typed:latin:)`.
    private func jumpCharacter(keyCode: Int64) -> Character? {
        KeyboardLayout.jumpCharacter(typed: translate(keyCode: keyCode)) {
            translate(keyCode: keyCode, latin: true)
        }
    }

    /// While unrebound, `/` and `\` also fire by the character a key types (#141), but only where the
    /// ASCII-capable layout types it too, so Hebrew Q (types /) is not a second search key (#242).
    private func defaultPanelKeyEvent(typed: Character, keyCode: Int64, shift: Bool, option: Bool,
                                      special: SpecialPanelKeys) -> Event? {
        let event: Event
        switch typed {
        case "/" where special.search == Self.defaultSearchKey: event = .toggleSearch
        case "\\" where special.tabDrill == Self.defaultTabDrillKey: event = .enterTabDrill
        default: return nil
        }
        return translate(keyCode: keyCode, shift: shift, option: option, latin: true) == typed ? event : nil
    }

    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            // Accessibility revoked is the common disable cause, and it's the one
            // that freezes the whole machine: an active session tap whose process
            // is no longer AX-trusted can NEVER be durably re-enabled, so every
            // re-enable attempt is a synchronous WindowServer IPC that stalls
            // while the WindowServer refuses — and because the WindowServer blocks
            // all system input on this active tap, those stalls are a system-wide
            // freeze. Don't even try once: a cheap local trust check (no XPC) lets
            // us bail on the first disable and hand off to main, which tears the
            // tap down. The storm gate below is the backstop for the AX-trusted
            // timeout-loop case (main thread wedged) and for the brief race where
            // the trust cache hasn't flipped yet.
            if !AccessibilityCheck.isTrusted {
                Log.hotkey.error("CGEventTap disabled and Accessibility not trusted — tearing down (no re-enable)")
                DispatchQueue.main.async { [weak self] in self?.onTapDisabledStorm() }
                return Unmanaged.passUnretained(event)
            }
            // Storm guard — TIMEOUT only. `kCGEventTapDisabledByUserInput` is the
            // secure-input / external-input kind of disable, NOT the watchdog
            // timeout, and it carries no freeze risk beyond what the AX-trust check
            // above already guards. On affected setups a secure-input source flaps
            // on/off ~1×/second, so the WindowServer streams `userInput` disables;
            // routing them through this gate tore the tap down and re-armed it on a
            // backoff every second, and during each backoff the ⌘-release was lost
            // — welding the switcher open so the tap swallowed ⌘W/⌘Q system-wide
            // (issue #16). For `userInput` just fall through and re-enable (as the
            // simple alt-tab handler does): under secure input the WindowServer
            // re-disables instantly and the always-armed Carbon survivor trigger
            // keeps ⌘Tab working; the tap re-takes over the moment it clears.
            //
            // The gate stays for TIMEOUT: re-enabling an active session tap the
            // WindowServer keeps timing out (AX still granted, main thread wedged)
            // pins this tap thread in synchronous WindowServer IPC, freezing the
            // whole machine — so a timeout burst still bails to main-thread recovery.
            if type == .tapDisabledByTimeout {
                let now = DispatchTime.now().uptimeNanoseconds
                let storming = disableGate.withLock { gate -> Bool in
                    if now &- gate.lastNs > Self.disableBurstWindowNs { gate.count = 0 }
                    gate.lastNs = now
                    gate.count += 1
                    return gate.count > Self.maxRapidReenables
                }
                if storming {
                    Log.hotkey.error("CGEventTap disabled repeatedly (storm) — bailing to main-thread recovery")
                    DispatchQueue.main.async { [weak self] in self?.onTapDisabledStorm() }
                    return Unmanaged.passUnretained(event)
                }
            }
            // Final trust re-check immediately before the re-enable closes the
            // TOCTOU window: AX can be revoked in the tiny gap since the check
            // above (the storm-gate lock op), and `tapEnable` on a just-untrusted
            // active tap is itself a WindowServer-stalling IPC. This keeps even a
            // single stray re-enable off an untrusted tap. Cold path (disables are
            // rare), so the extra local trust read costs nothing measurable.
            guard AccessibilityCheck.isTrusted else {
                DispatchQueue.main.async { [weak self] in self?.onTapDisabledStorm() }
                return Unmanaged.passUnretained(event)
            }
            // Re-enable INSIDE the ports lock so a concurrent `uninstall()` (which
            // nils the ports under the same lock, then disables on its snapshot)
            // can't race us into re-enabling a tap it just tore down: either we win
            // the lock and enable before uninstall nils it — and uninstall's own
            // tapEnable(false) on the snapshot then wins the end state — or
            // uninstall wins, we observe `tap == nil`, and bail. `isSwitchingNow()`
            // is read BEFORE taking the lock to avoid nesting the two locks.
            // Holding the ports lock across `tapEnable` is fine on this cold path:
            // the WindowServer IPC never re-enters this lock, and we only reach
            // here when AX is trusted (so the call returns promptly).
            let switchingNow = isSwitchingNow()
            ports.withLockUnchecked { state in
                guard let tap = state.tap else { return }
                CGEvent.tapEnable(tap: tap, enable: true)
                // Re-arm the pointer tap only if it should currently be live (i.e.
                // the switcher is open); otherwise it stays disabled as intended.
                if let auxTap = state.auxTap, switchingNow {
                    CGEvent.tapEnable(tap: auxTap, enable: true)
                }
            }
            // A watchdog timeout is rare and worth a warning; a userInput disable
            // (secure-input flap) can stream ~1×/s, so log it at debug to avoid
            // spamming the default log while still being inspectable.
            if type == .tapDisabledByTimeout {
                Log.hotkey.warning("CGEventTap disabled (timeout), re-enabling")
            } else {
                Log.hotkey.debug("CGEventTap disabled (userInput), re-enabling")
            }
            return Unmanaged.passUnretained(event)
        }

        if recordingFlag.withLock({ $0 }) {
            // Consume keyDowns (so ⌘Tab etc. don't trigger the system switcher)
            // and forward a copy to the recorder. Let modifier changes through.
            if type == .keyDown, let copy = event.copy() {
                let box = EventBox(copy)
                DispatchQueue.main.async { [weak self] in
                    self?.onRecordingKeyDown(box.event)
                }
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .scrollWheel {
            // Step the open switcher with a mouse wheel. Only acts while the
            // switcher is already showing; never opens it from idle. Inert
            // while drilled into a tab strip — an app-list step there would
            // desync the highlight from the strip.
            guard isSwitchingNow(), scrollEnabledFlag.withLock({ $0 }),
                  !tabDrillFlag.withLock({ $0 }) else {
                return Unmanaged.passUnretained(event)
            }
            let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            if !continuous {
                let delta = event.getIntegerValueField(.scrollWheelEventDeltaAxis1)
                guard delta != 0 else { return Unmanaged.passUnretained(event) }
                deliver(Self.scrollStep(delta: Int(delta), reverse: scrollReverseFlag.withLock { $0 }))
                return nil
            }
            // Continuous scrolls: trackpad and Magic Mouse gestures carry a
            // scroll or momentum phase — pass those straight through so
            // two-finger scrolling stays free and the trackpad keeps its
            // three-finger swipe. A continuous scroll with NO phase is a
            // driver-smoothed mouse wheel (Logitech Options, many Bluetooth
            // mice — issue #68): the user rolled a physical wheel and expects
            // a step, so accumulate the line-fraction deltas and step per
            // `continuousScrollStepLines`, swallowing the events like the
            // discrete path does.
            let phase = event.getIntegerValueField(.scrollWheelEventScrollPhase)
            let momentum = event.getIntegerValueField(.scrollWheelEventMomentumPhase)
            guard phase == 0, momentum == 0 else {
                return Unmanaged.passUnretained(event)
            }
            let lineDelta = event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1)
            guard lineDelta != 0 else { return Unmanaged.passUnretained(event) }
            let now = DispatchTime.now().uptimeNanoseconds
            let steps = continuousScrollState.withLock { state -> Int in
                if now &- state.lastNs > Self.continuousScrollResetNs { state.acc = 0 }
                state.lastNs = now
                let result = Self.accumulateContinuousScroll(
                    accumulated: state.acc, delta: lineDelta,
                    threshold: Self.continuousScrollStepLines)
                state.acc = result.remainder
                return result.steps
            }
            if steps != 0 {
                let step = Self.scrollStep(delta: steps, reverse: scrollReverseFlag.withLock { $0 })
                // A single flick can cross several thresholds; cap the burst
                // so one event can never flood the selection.
                for _ in 0..<min(abs(steps), 3) {
                    deliver(step)
                }
            }
            return nil
        }

        if type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown {
            // While the switcher is open, a mouse-down inside the panel is
            // swallowed and handed back through the event channel instead of
            // passing through the tap. A passed-through click stays visible to
            // every later session tap and global monitor — utilities like
            // EasyMoveResize see the held trigger modifier + mouse-down and
            // steal the click as their own window-drag gesture (#36).
            // Re-posting a copy as an NSEvent can't replace pass-through:
            // `NSEvent(cgEvent:)` yields a windowless event that
            // `NSApplication.sendEvent` silently drops.
            //
            // A click outside the panel keeps the click-outside-to-dismiss
            // behavior: swallowed + dismiss when enabled, pass-through when not.
            // Every left press resets the flag, so a store racing `setSwitching(false)` can't
            // outlive its gesture and swallow the next session's first mouse-up.
            if type == .leftMouseDown { leftDownSwallowed.withLock { $0 = false } }
            guard isSwitchingNow(), let frame = panelFrame(at: event.location) else {
                return Unmanaged.passUnretained(event)
            }
            if frame.contains(event.location) {
                // Right/middle clicks are swallowed without delivery — the
                // panel ignores them, but no button may reach a third-party
                // monitor while the trigger modifier is held.
                if type == .leftMouseDown {
                    leftDownSwallowed.withLock { $0 = true }
                    deliver(.panelClick(Self.windowPoint(
                        forClick: event.location, inPanelFrame: frame)))
                }
                return nil
            }
            if clickDismissFlag.withLock({ $0 }) {
                deliver(.dismiss)
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if type == .leftMouseDragged || type == .leftMouseUp {
            let isUp = type == .leftMouseUp
            let swallowed = leftDownSwallowed.withLock { state -> Bool in
                defer { if isUp { state = false } }
                return state
            }
            guard isSwitchingNow(), swallowed else { return Unmanaged.passUnretained(event) }
            guard let frame = panelFrame(at: event.location) else {
                Log.hotkey.debug("panel mouse-up or drag swallowed with no panel frame")
                return nil
            }
            let point = Self.windowPoint(forClick: event.location, inPanelFrame: frame)
            if isUp {
                deliver(.panelMouseUp(point))
            } else {
                deliverCoalescedDrag(to: point)
            }
            return nil
        }

        let cfg = config.withLock { $0 }
        let flags = event.flags
        // A disabled trigger (nil key) holds nothing — so it never contributes to
        // `anyModHeld` (which keeps the panel open / drives Esc) and never matches.
        let appModHeld = cfg.appKey != nil && flags.contains(cfg.appModifier)
        let windowModHeld = cfg.windowKey != nil && flags.contains(cfg.windowModifier)
        // The switcher stays open while either trigger's hold modifier is down.
        let anyModHeld = appModHeld || windowModHeld
        // Publish the LIVE trigger-hold state (from real event flags, reached by both
        // keyDown and flagsChanged) for the controller's stranded-panel fast path.
        // Truthful — unlike CGEventSource.flagsState, which can latch ⌘-held across a
        // secure-input flap (issue #16). One cheap store on the hot path.
        liveTriggerHoldFlag.withLock { $0 = anyModHeld }
        let shiftHeld = flags.contains(.maskShift)
        let tabDrillNow = tabDrillFlag.withLock { $0 }
        // While switching, the modifier that holds the panel open (⌥Tab, ⌃Tab) is
        // not a chord modifier, or every arrow would move or tile the window (#303).
        let switchHoldModifiers = anyModHeld && isSwitchingNow()
            ? (appModHeld ? cfg.appModifier : []).union(windowModHeld ? cfg.windowModifier : [])
            : []
        // Option + arrow (while the switcher is open) moves the highlighted
        // window between displays/Spaces instead of moving the selection. Option
        // is used rather than Shift because Shift already steps the selection
        // backwards (see the flagsChanged handler below).
        let optionHeld = Self.chordModifierHeld(.maskAlternate, flags: flags,
                                                switchHoldModifiers: switchHoldModifiers)
        // Control + arrow (while the switcher is open) arranges the highlighted
        // window on its current screen — tile to a half, maximize, or center —
        // without leaving the switcher. Distinct from Option (move to display).
        let controlHeld = Self.chordModifierHeld(.maskControl, flags: flags,
                                                 switchHoldModifiers: switchHoldModifiers)
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)

        if type == .keyDown {
            // Browser tab drill-in: while drilled, the usual nav chords step
            // through the tab strip instead of the app list. Esc exits the
            // drill (one level up — the panel stays open).
            if tabDrillNow && isSwitchingNow() {
                if anyModHeld, let appKey = cfg.appKey, Self.chordKeyMatches(keyCode, appKey) {
                    deliver(shiftHeld ? .tabPrev : .tabNext); return nil
                }
                if keyCode == Self.escKey {
                    deliver(.exitTabDrill); return nil
                }
                // ↑/↓ step every drill too, so the window shelf's List (#211) reads top to bottom.
                if keyCode == Self.leftArrow || keyCode == Self.upArrow {
                    deliver(.tabPrev); return nil
                }
                if keyCode == Self.rightArrow || keyCode == Self.downArrow {
                    deliver(.tabNext); return nil
                }
                if keyCode == Self.returnKey || keyCode == Self.keypadEnterKey || keyCode == Self.spaceKey {
                    deliver(.commitTab); return nil
                }
                // The tab-drill key toggles the strip back off — same key in and
                // out, so the user can dismiss the drill without reaching for Esc.
                let drillKey = specialKeys.withLock { $0.tabDrill }
                if keyCode == drillKey {
                    deliver(.exitTabDrill); return nil
                }
                if drillKey == Self.defaultTabDrillKey,
                   let ch = translate(keyCode: keyCode, shift: shiftHeld, option: optionHeld), ch == "\\" {
                    deliver(.exitTabDrill); return nil
                }
                if let action = panelKeyMap.withLock({ $0[keyCode] }) {
                    deliver(Self.panelActionEvent(action, optionHeld: optionHeld, drilled: true)); return nil
                }
                // Any other key while drilled is swallowed so it doesn't
                // accidentally fire letter jump.
                return nil
            }
            // "Ignore shortcuts" exception: while idle, let the trigger chord
            // fall through to the focused app instead of opening the switcher.
            // Only when not already switching — an open switcher still navigates.
            let switchingNow = isSwitchingNow()
            let suppressTrigger = !switchingNow && suppressTriggerFlag.withLock { $0 }
            // While IDLE the trigger must match its chord exactly (modulo an
            // extra Shift for reverse cycling) so unrelated combos that merely
            // contain the trigger modifier — ⌘⌥⌃`, ⌘⌥Tab — pass through to
            // other apps instead of opening the switcher (issue #79). Once the
            // switcher is open the superset `appModHeld`/`windowModHeld` keeps
            // cycling alive with ⌥/⌃/⇧ window-management chord keys held.
            if appModHeld, let appKey = cfg.appKey, Self.chordKeyMatches(keyCode, appKey),
               switchingNow || Self.triggerChordMatches(flags, configured: cfg.appModifier) {
                if suppressTrigger { return Unmanaged.passUnretained(event) }
                triggerHandFlag.withLock { $0 = Self.hand(holding: flags) }
                let dir: Event = shiftHeld ? .prevApp : .nextApp
                deliver(dir)
                return nil
            }
            if windowModHeld, let windowKey = cfg.windowKey, Self.chordKeyMatches(keyCode, windowKey),
               switchingNow || Self.triggerChordMatches(flags, configured: cfg.windowModifier) {
                if suppressTrigger { return Unmanaged.passUnretained(event) }
                triggerHandFlag.withLock { $0 = Self.hand(holding: flags) }
                let dir: Event = shiftHeld ? .prevWindow : .nextWindow
                deliver(dir)
                return nil
            }
            // Modifier+Esc is the switcher's cancel chord — but only while a
            // switch is in flight (a `.primed` quick switch counts). Swallowing
            // it unconditionally ate ⌘Esc (Raycast) and ⌥Esc (Speak Selection)
            // system-wide whenever the hold modifier matched (issues #49, #73).
            if anyModHeld && switchingNow && keyCode == Self.escKey {
                deliver(.escape)
                return nil
            }
            // GLOBAL window-management chords (switcher CLOSED). Match the full
            // chord — Command included — and arrange the frontmost window via
            // the tap, so it works without a registered global Carbon hot key.
            // The OPEN switcher handles the same physical chord through
            // `windowMgmtMap` (Command dropped) in the switching branch below,
            // so this is gated on not-switching to avoid double handling.
            if !isSwitchingNow() {
                let cmdHeld = flags.contains(.maskCommand)
                let fullBits = (controlHeld ? 1 : 0) | (optionHeld ? 2 : 0)
                    | (shiftHeld ? 4 : 0) | (cmdHeld ? 8 : 0)
                if fullBits != 0 {
                    let chord = Self.wmFullChordKey(keyCode: keyCode, modBits: fullBits)
                    if let wmEvent = windowMgmtFullMap.withLock({ $0[chord] }) {
                        deliver(wmEvent)
                        return nil
                    }
                }
            }
            if isSwitchingNow() {
                // The search and tab-drill keys (#169) are read once here, and
                // handled outside the `isPanelPresented()` gate below: both must
                // still fire during the `.primed` reveal delay, or holding ⌘ and
                // immediately hitting `/` would leak the keystroke to the app the
                // user is switching away from.
                let special = specialKeys.withLock { $0 }
                // Drill-in trigger. The controller no-ops if the highlighted row
                // has no tab group or tab drill-in is off, so this is safe to
                // always emit.
                if keyCode == special.tabDrill {
                    deliver(.enterTabDrill); return nil
                }
                if isSearchingNow() {
                    // Navigation/commit/escape still work; everything printable
                    // (incl. space and w/m/h/q) feeds the query, Delete is
                    // backspace, and `/` toggles search back off.
                    switch keyCode {
                    case Self.leftArrow:
                        deliver(.spatialLeft); return nil
                    case Self.rightArrow:
                        deliver(.spatialRight); return nil
                    case Self.upArrow:
                        deliver(.prevRow); return nil
                    case Self.downArrow:
                        deliver(.nextRow); return nil
                    case Self.returnKey, Self.keypadEnterKey:
                        deliver(.commit); return nil
                    case Self.escKey:
                        deliver(.escape); return nil
                    case Self.deleteKey:
                        deliver(.searchBackspace); return nil
                    case special.search:
                        deliver(.toggleSearch); return nil
                    default:
                        // Match the actual chord, including any switcher hold modifier.
                        // macOS receives the original event, so it must see the same flags.
                        let modifiers = flags.intersection(Self.triggerComparableMask.union(.maskSecondaryFn))
                        if inputSourceShortcuts.withLock({ shortcuts in
                            shortcuts.contains { $0.key == keyCode && $0.modifiers == modifiers }
                        }) {
                            return Unmanaged.passUnretained(event)
                        }
                        // Modifier-aware translation, so a character that needs
                        // ⇧/⌥ on the active layout (digits on French AZERTY, a
                        // shifted `/`) types what the user actually pressed —
                        // and `/`/`\` keep their panel meaning wherever they
                        // live, as long as they are still the bound keys
                        // (issues #141, #169).
                        if let ch = translate(keyCode: keyCode, shift: shiftHeld, option: optionHeld),
                           let scalar = ch.unicodeScalars.first,
                           scalar.value >= 0x20, scalar.value != 0x7F {
                            deliver(defaultPanelKeyEvent(typed: ch, keyCode: keyCode, shift: shiftHeld,
                                                         option: optionHeld, special: special)
                                    ?? .searchInput(ch))
                            return nil
                        }
                    }
                } else {
                    // Rebindable window-management chords (#7): if the current
                    // modifier+key matches a configured chord (default ⌃+arrow),
                    // arrange the highlighted window. Checked before the plain
                    // arrow handling so a bound chord wins; a chord needs ≥1 of
                    // ⌃/⌥/⇧ so bare arrows still navigate.
                    let wmBits = (controlHeld ? 1 : 0) | (optionHeld ? 2 : 0) | (shiftHeld ? 4 : 0)
                    if wmBits != 0 {
                        let chord = Self.wmChordKey(keyCode: keyCode, modBits: wmBits)
                        if let wmEvent = windowMgmtMap.withLock({ $0[chord] }) {
                            deliver(wmEvent)
                            return nil
                        }
                    }
                    switch keyCode {
                    case Self.leftArrow:
                        deliver(optionHeld ? .moveWindowLeft : .spatialLeft)
                        return nil
                    case Self.rightArrow:
                        deliver(optionHeld ? .moveWindowRight : .spatialRight)
                        return nil
                    case Self.upArrow:
                        deliver(optionHeld ? .moveWindowUp : .prevRow)
                        return nil
                    case Self.downArrow:
                        deliver(optionHeld ? .moveWindowDown : .nextRow)
                        return nil
                    case Self.returnKey, Self.keypadEnterKey, Self.spaceKey:
                        deliver(.commit); return nil
                    case Self.escKey:
                        deliver(.escape); return nil
                    case special.search:
                        deliver(.toggleSearch); return nil
                    default:
                        // Rebindable in-panel action keys (#5). Checked before the
                        // letter-jump fallback so a bound key suppresses jumping,
                        // exactly as the old hardcoded W/M/H/Q did. ⌘+⌥+Q still
                        // escalates Quit to force-quit (SIGKILL). Full screen is
                        // bound here too (default ⌘F) — rebindable like the rest.
                        // Only swallow the in-panel action keys + letter-jump
                        // while a panel is actually on screen. During `.primed`
                        // (switching, but panel not yet presented) the controller
                        // no-ops all of these anyway — yet consuming the keystroke
                        // here would still sink ⌘W/⌘Q/⌘M/⌘H/⌘F and bare letters
                        // from the focused app. A `.primed` stranded by a lost
                        // reveal/commit would do so persistently — the
                        // "Cmd+Q/W stop working after a while" bug (issue #16).
                        // Gating on a visible panel makes them pass through with
                        // no panel up, independent of any timer.
                        if isPanelPresented() {
                            // Weld self-heal (issue #16 residual). On a live keyDown
                            // the tap is alive, so `anyModHeld` (from event.flags,
                            // computed at the top of this handler) is the TRUE live
                            // modifier state — unlike `CGEventSource.flagsState`,
                            // which latches a lie reporting ⌘-held after a ⌘-up was
                            // dropped during a secure-input tap-disable. A held-chord
                            // panel reaching this swallow gate with the hold modifier
                            // physically up is provably welded: tear it down with NO
                            // commit and NO focus yank (.dismiss restores the app the
                            // user came from), then SWALLOW this key — present() made
                            // us key/active (SwitcherPanel.canBecomeKey + NSApp
                            // .activate), so passing it through would route it to our
                            // own panel and lose it; the user's next keystroke lands
                            // on the restored app. `!anyModHeld` is ordered first so a
                            // genuinely-held ⌘ short-circuits BEFORE the lock read,
                            // keeping the default reveal/commit path lock-free.
                            if !anyModHeld && modifierHeldPanelFlag.withLock({ $0 }) {
                                deliver(.dismiss)
                                return nil
                            }
                            // Vim navigation: h/j/k/l mirror the bare arrows.
                            // Opt-in because h overlaps the default Hide panel
                            // binding and j/k/l overlap letter-jump. Checked
                            // before `panelKeyMap` and letter-jump so an enabled
                            // vim toggle wins over both. The trigger's hold
                            // modifier(s) are intentionally NOT gated out: the
                            // panel is held open by whatever modifier the user
                            // recorded (⌘ by default, ⌥ for an ⌥Tab trigger —
                            // issue #71), so vim nav — like the letter-jump
                            // below — must fire while it is down; any modifier
                            // beyond the held trigger's own still passes the
                            // keystroke through. Search mode is handled in the
                            // `isSearchingNow()` branch above, so the query
                            // swallows these letters there. While vim is on,
                            // h/j/k/l are also unioned into `reservedLetters`, so
                            // hint generation never assigns them as letter-jump
                            // hints the tap would silently swallow here.
                            //
                            // The jump character is needed only by the vim check, a
                            // visible custom quick-jump hint and the letter jump, so
                            // it is computed only when one of those runs. With none
                            // of them, a bound action key (⌘W/⌘M/⌘H/⌘Q/⌘F)
                            // short-circuits in `panelKeyMap` without a translate.
                            let vimOn = vimNavigationFlag.withLock { $0 }
                            var jumpChar: Character? = vimOn ? jumpCharacter(keyCode: keyCode) : nil
                            if vimOn,
                               Self.onlyTriggerModifiersHeld(
                                   flags,
                                   heldTriggerModifiers: (appModHeld ? cfg.appModifier : [])
                                       .union(windowModHeld ? cfg.windowModifier : [])),
                               let ch = jumpChar,
                               let vimEvent = Self.vimNavigationEvent(for: Character(ch.lowercased())) {
                                deliver(vimEvent)
                                return nil
                            }
                            // A persistent app mapping is useful only if it can
                            // claim the requested letter (W → WhatsApp is the
                            // common case, despite W also being Close). Override
                            // a bare action binding only while that exact custom
                            // hint is visible; otherwise the action keeps its
                            // normal behavior. Option/Control-modified actions
                            // remain available by the helper's contract.
                            let activeQuickJumps = activeQuickJumpLetters.withLock { $0 }
                            if !activeQuickJumps.isEmpty {
                                if jumpChar == nil { jumpChar = jumpCharacter(keyCode: keyCode) }
                                if let letter = Self.prioritizedQuickJumpLetter(
                                    for: jumpChar,
                                    activeLetters: activeQuickJumps,
                                    optionHeld: optionHeld,
                                    controlHeld: controlHeld
                                ) {
                                    deliver(.letterInput(letter))
                                    return nil
                                }
                            }
                            // Bound in-panel action keys (#5) win over the
                            // type-to-search opener below: the panel is held by ⌘,
                            // so a W keystroke IS the recorded ⌘W — it must close
                            // the window, not type "w" into a fresh query. To type
                            // a bound letter into search, open it with / first (the
                            // `isSearchingNow()` branch swallows everything
                            // printable) or clear the binding in Settings, which
                            // removes the key from this map and frees the letter
                            // for the opener.
                            if let action = panelKeyMap.withLock({ $0[keyCode] }) {
                                deliver(Self.panelActionEvent(action, optionHeld: optionHeld, drilled: false))
                                return nil
                            }
                            // Layout-aware `/` and `\` chords: on layouts where
                            // these characters need a modifier (French AZERTY:
                            // `/` is ⇧:, `\` is ⌥⇧), match the character the
                            // held chord actually types (issue #141). Bare-key
                            // layouts are covered by the keycode cases above
                            // and the bare-translate check below. Only while the
                            // key is unrebound — see `defaultSearchKey`.
                            if shiftHeld || optionHeld,
                               let ch = translate(keyCode: keyCode, shift: shiftHeld, option: optionHeld),
                               let event = defaultPanelKeyEvent(typed: ch, keyCode: keyCode, shift: shiftHeld,
                                                                option: optionHeld, special: special) {
                                deliver(event); return nil
                            }
                            // Type-to-search opener: route every unbound letter and
                            // digit into the query instead of letter-jump, so a
                            // search like "figma" or "1password" works — in any
                            // keyboard layout. After the vim check so h/j/k/l still
                            // navigate. ⌥/⌃ pass through (⌘ holds the panel open, ⇧
                            // is a capital). Only the first keystroke routes here —
                            // `enterSearch` then sets search mode, after which the
                            // `isSearchingNow()` branch handles all input.
                            // A query types the active layout; otherwise the key reads as its jump letter (#184).
                            let typeToSearch = typeToSearchFlag.withLock { $0 }
                            let keyChar = typeToSearch
                                ? translate(keyCode: keyCode)
                                : (jumpChar ?? jumpCharacter(keyCode: keyCode))
                            if typeToSearch, !optionHeld, !controlHeld,
                               let ch = keyChar, let lower = Self.typeToSearchLetter(for: ch) {
                                deliver(.letterInput(lower))
                                return nil
                            }
                            if let letter = keyChar {
                                if let event = defaultPanelKeyEvent(typed: letter, keyCode: keyCode, shift: false,
                                                                    option: false, special: special) {
                                    deliver(event); return nil
                                }
                                if let lower = Self.letterJumpLetter(
                                    for: letter, optionHeld: optionHeld, controlHeld: controlHeld,
                                    reserved: reservedLetters.withLock { $0 }
                                ) {
                                    deliver(.letterInput(lower))
                                    return nil
                                }
                            }
                        }
                    }
                }
            }
        } else if type == .flagsChanged {
            // Detect Shift press transition (off → on) while switcher is open
            // so the user can step backwards without re-pressing Tab.
            let wasShift = shiftWasHeld.withLock { current -> Bool in
                let prev = current
                current = shiftHeld
                return prev
            }
            // Not while drilled into a tab strip (an app step would desync the
            // highlight from the strip) or typing in search (Shift for a
            // capital must not move the selection). Also off when the user opted
            // a bare-Shift step out (#45) — ⌘⇧Tab still steps explicitly through
            // the keyDown path in both modes regardless.
            let shiftStepsBack = anyModHeld && !tabDrillNow
                && shiftTapStepsBackwardFlag.withLock({ $0 })
                && isSwitchingNow() && !isSearchingNow()
            if shiftHeld && !wasShift && shiftStepsBack {
                // Immediate first step (a quick tap is exactly one), then a held
                // Shift keeps stepping back at the key-repeat pace until release
                // — the modifier-key counterpart to a held Tab going forward.
                deliver(.stepSelection(-1))
                startShiftRepeat()
            } else if wasShift && !shiftHeld {
                // Shift released: stop the backward repeat.
                stopShiftRepeat()
            }
            // `.releaseCmd` only means anything while the switcher is open
            // (releasing the hold modifier commits the selection). When idle
            // this fires on *every* modifier release system-wide — every ⌘C/⌘V,
            // every Shift for a capital letter — and each one would dispatch a
            // no-op `commit()` to the main thread. Gate it on switching so idle
            // typing costs nothing on the main run loop.
            if !anyModHeld && isSwitchingNow() {
                // The hold modifier went up (commit) while Shift may still be
                // down — kill the backward repeat before the panel closes.
                stopShiftRepeat()
                deliver(.releaseCmd)
            }
        }
        return Unmanaged.passUnretained(event)
    }

    private func deliver(_ event: Event) {
        DispatchQueue.main.async { [weak self] in self?.onEvent(event) }
    }

    /// At most one drag hop in flight, carrying the newest point: a 1000 Hz mouse
    /// would otherwise queue a main-thread hit test per event.
    private func deliverCoalescedDrag(to point: CGPoint) {
        let isFirst = pendingDragPoint.withLock { pending -> Bool in
            defer { pending = point }
            return pending == nil
        }
        guard isFirst else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, let point = pendingDragPoint.withLock({ pending -> CGPoint? in
                defer { pending = nil }
                return pending
            }) else { return }
            onEvent(.panelMouseDragged(point))
        }
    }
}
