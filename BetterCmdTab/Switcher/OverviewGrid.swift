import AppKit
import BetterShortcuts

extension DesktopLayout {
    func allowsTiling(fullscreen: Bool, membership: Set<UInt64>) -> Bool {
        guard !fullscreen else { return false }
        let targets = spaces.filter { membership.contains($0.id) }
        return !targets.isEmpty && targets.allSatisfy(\.isDesktop)
    }
}

extension DesktopWindows {
    /// Iterate the front-to-back inventory once so sticky windows occur once in search.
    func results(space: UInt64, visible: Set<UInt64>, query: String, labels: (CGWindowID) -> (String, String)?) -> [CGWindowID] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty { return windows(on: space) }
        return order.filter { id in
            guard let spaces = membership[id], !visible.isDisjoint(with: spaces),
                  let (app, title) = labels(id) else { return false }
            return FuzzyMatch.matches(query: term, appName: app, windowTitle: title)
        }
    }
}

@MainActor
final class OverviewGrid: NSObject, NSSearchFieldDelegate {
    private unowned let panel: SpacePanel
    private let search = NSSearchField()
    private let scroll = NSScrollView()
    private let grid = NSView()
    private var cards: [OverviewCard] = []
    private var selected = 0
    private var stripFocused = false
    private var timer: Timer?
    private var columns = 1
    private var target: SwitcherRow? {
        guard !stripFocused, cards.indices.contains(selected) else { return nil }
        return panel.rows[cards[selected].id]
    }

    init(panel: SpacePanel, size: CGSize, top: CGFloat) {
        self.panel = panel
        super.init()
        search.frame = CGRect(x: size.width / 4, y: size.height - top + 8, width: size.width / 2, height: 28)
        search.placeholderString = String(localized: "Search")
        search.delegate = self
        panel.canvas.addSubview(search)
        scroll.frame = CGRect(x: 24, y: 16, width: size.width - 48, height: max(1, panel.strip.frame.minY - 32))
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.documentView = grid
        panel.canvas.addSubview(scroll)
    }

    func start() {
        panel.makeFirstResponder(search)
        inventory = currentInventory()
        // Observe the existing AX cache only while visible. Don't enumerate
        // windows or repeat captures on every tick.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkInventory() }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private struct Entry: Equatable {
        let minimized: Bool
        let hidden: Bool
        let title: String
    }

    private var inventory: [CGWindowID: Entry] = [:]
    private func checkInventory() {
        guard !panel.loading else { return }
        let snapshot = currentInventory()
        guard snapshot != inventory else { return }
        inventory = snapshot
        panel.reload()
    }

    private func currentInventory() -> [CGWindowID: Entry] {
        var snapshot: [CGWindowID: Entry] = [:]
        for app in panel.catalog.entries.values where !app.app.isTerminated {
            let hidden = app.app.isHidden
            for window in app.windows {
                snapshot[window.cgWindowID] = Entry(minimized: window.isMinimized, hidden: hidden, title: window.title)
            }
        }
        return snapshot
    }

    func controlTextDidChange(_ obj: Notification) {
        stripFocused = false
        selected = 0
        update(preserve: false)
    }

    func selectSpace(_ index: Int) {
        search.stringValue = ""
        stripFocused = true
        selected = 0
        panel.move(by: index - panel.selected)
        panel.makeFirstResponder(search)
    }

    func update(preserve: Bool = true) {
        let old = preserve ? target?.cgWindowID : nil
        let spaces = panel.layout.spaces
        let ids = panel.windows.results(space: spaces[panel.selected].id, visible: Set(spaces.map(\.id)), query: search.stringValue) { id in
            panel.rows[id].map { ($0.appName, $0.windowTitle) }
        }
        selected = old.flatMap { ids.firstIndex(of: $0) } ?? min(selected, max(0, ids.count - 1))
        cards.forEach { $0.removeFromSuperview() }
        let width = scroll.contentSize.width
        columns = max(1, Int(width / 290))
        let cell = CGSize(width: width / CGFloat(columns), height: min(230, max(140, scroll.contentSize.height)))
        let lines = (ids.count + columns - 1) / columns
        grid.frame.size = CGSize(width: width, height: max(scroll.contentSize.height, CGFloat(lines) * cell.height))
        cards = ids.enumerated().compactMap { index, id in
            guard let row = panel.rows[id] else { return nil }
            let frame = CGRect(x: CGFloat(index % columns) * cell.width,
                               y: grid.frame.height - CGFloat(index / columns + 1) * cell.height, width: cell.width, height: cell.height)
            let numbers = spaces.indices.filter { panel.windows.membership[id]?.contains(spaces[$0].id) == true }
            let prefix = search.stringValue.isEmpty ? "" : numbers.map { String($0 + 1) }.joined(separator: ", ") + "  ·  "
            let card = OverviewCard(frame: frame.insetBy(dx: 6, dy: 6), row: row, prefix: prefix, canTile: canTile(row))
            card.onAction = { [weak self] action in
                guard let self else { return }
                stripFocused = false
                selected = index
                highlight()
                performAction(action)
            }
            grid.addSubview(card)
            return card
        }
        refreshImages()
        highlight()
    }

    func refreshImages() {
        guard panel.previews else { return }
        for card in cards where card.preview.image == nil {
            card.preview.image = WindowThumbnailCache.shared.image(for: card.id)
        }
    }

    private func highlight() {
        for (i, card) in cards.enumerated() {
            card.layer?.borderWidth = !stripFocused && selected == i ? 3 : 0
        }
        if cards.indices.contains(selected) { grid.scrollToVisible(cards[selected].frame) }
    }

    private func canTile(_ row: SwitcherRow) -> Bool {
        panel.layout.allowsTiling(fullscreen: row.isFullscreen, membership: panel.windows.membership[row.cgWindowID] ?? [])
    }

    func arrange(_ arrangement: WindowArrangement) {
        guard let row = target, canTile(row), let window = row.window else { return }
        Activator.arrange(window: window, arrangement)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in self?.panel.reload() }
    }

    private func performAction(_ action: OverviewAction) {
        guard let row = target else { return }
        switch action {
        case .focus:
            panel.finish()
            Activator.activate(row, instantSpace: Preferences.shared.instantSpaceSwitch) {}
        case .close: Activator.closeWindow(row)
        case .minimize: Activator.minimizeWindow(row)
        case .quit: _ = Activator.quitApp(row, force: false)
        case .left: arrange(.tileLeftHalf)
        case .right: arrange(.tileRightHalf)
        case .top: arrange(.tileTopHalf)
        case .bottom: arrange(.tileBottomHalf)
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        let key = SwitchTarget.switchApps.storageKey
        let bindings: [(BetterShortcuts.Name, OverviewAction)] = [
            (.panelClose(for: key), .close), (.panelMinimize(for: key), .minimize), (.panelQuit(for: key), .quit)
        ]
        for (name, action) in bindings {
            if let shortcut = BetterShortcuts.getShortcut(for: name), shortcut.carbonKeyCode == Int(event.keyCode),
               event.modifierFlags.intersection([.command, .option, .control, .shift]) == shortcut.modifiers {
                if !event.isARepeat { performAction(action) }
                return true
            }
        }
        switch event.keyCode {
        case 53: panel.finish()
        case 36, 76:
            if stripFocused || (cards.isEmpty && search.stringValue.isEmpty) { panel.commit() }
            else { performAction(.focus) }
        case 48:
            if search.stringValue.isEmpty {
                selectSpace(panel.layout.step(panel.selected, by: event.modifierFlags.contains(.shift) ? -1 : 1))
            } else {
                step(event.modifierFlags.contains(.shift) ? -1 : 1)
            }
        case 123, 124:
            let delta = event.keyCode == 123 ? -1 : 1
            if stripFocused || cards.isEmpty && search.stringValue.isEmpty {
                selectSpace(panel.layout.step(panel.selected, by: delta))
            } else { step(delta) }
        case 126:
            if selected < columns && search.stringValue.isEmpty { selectSpace(panel.selected) }
            else { step(-columns) }
        case 125: step(stripFocused ? 0 : columns)
        default:
            guard search.stringValue.isEmpty, let number = Int(event.charactersIgnoringModifiers ?? ""),
                  (1...9).contains(number), number <= panel.layout.spaces.count else { return false }
            panel.selected = number - 1
            panel.commit()
        }
        return true
    }

    private func step(_ delta: Int) {
        guard !cards.isEmpty else { return }
        stripFocused = false
        selected = min(cards.count - 1, max(0, selected + delta))
        highlight()
    }
}

private enum OverviewAction: Int {
    case focus, close, minimize, quit, left, right, top, bottom
}

private final class OverviewCard: NSView {
    let id: CGWindowID
    let preview = NSImageView()
    private let actions = NSStackView()
    var onAction: ((OverviewAction) -> Void)?

    init(frame: CGRect, row: SwitcherRow, prefix: String, canTile: Bool) {
        id = row.cgWindowID
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderColor = NSColor.controlAccentColor.cgColor
        layer?.backgroundColor = NSColor.quaternaryLabelColor.cgColor
        preview.frame = CGRect(x: 10, y: 42, width: frame.width - 20, height: frame.height - 52)
        preview.imageScaling = .scaleProportionallyUpOrDown
        addSubview(preview)
        if row.isMinimized { preview.alphaValue = 0.5 }
        let icon = NSImageView(frame: CGRect(x: 10, y: 8, width: 26, height: 26))
        icon.image = row.icon
        addSubview(icon)
        let label = NSTextField(labelWithString: prefix + row.appName + "  " + row.windowTitle)
        label.frame = CGRect(x: 42, y: 11, width: frame.width - 54, height: 20)
        label.lineBreakMode = .byTruncatingTail
        label.toolTip = label.stringValue
        addSubview(label)
        actions.orientation = .horizontal
        actions.spacing = 2
        let buttons: [(OverviewAction, String, BetterShortcuts.Name)] = [
            (.close, "xmark", .panelClose), (.minimize, "minus", .panelMinimize), (.quit, "power", .panelQuit),
            (.left, "arrow.left", .windowTileLeft), (.right, "arrow.right", .windowTileRight),
            (.top, "arrow.up", .windowTileTop), (.bottom, "arrow.down", .windowTileBottom)
        ]
        for (action, symbol, name) in buttons where canTile || action.rawValue < OverviewAction.left.rawValue {
            guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: name.displayName) else { continue }
            let button = NSButton(image: image, target: self, action: #selector(pressed(_:)))
            button.toolTip = name.displayName
            button.tag = action.rawValue
            button.bezelStyle = .rounded
            button.controlSize = .small
            actions.addArrangedSubview(button)
        }
        let barWidth = min(frame.width - 16, actions.fittingSize.width)
        actions.frame = CGRect(x: (frame.width - barWidth) / 2, y: frame.height - 36, width: barWidth, height: 28)
        actions.isHidden = true
        addSubview(actions)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: self))
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }
    override func mouseEntered(with event: NSEvent) { actions.isHidden = false }
    override func mouseExited(with event: NSEvent) { actions.isHidden = true }
    override func mouseDown(with event: NSEvent) { onAction?(.focus) }

    @objc private func pressed(_ sender: NSButton) {
        if let action = OverviewAction(rawValue: sender.tag) { onAction?(action) }
    }
}
