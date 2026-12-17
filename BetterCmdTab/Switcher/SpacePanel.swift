import AppKit
import BetterShortcuts

/// A separate non-activating session. No Space queries, captures or monitors
/// are installed by the ordinary app/window switching paths.
@MainActor
final class SpacePanel: NSPanel {
    private static var session: SpacePanel?
    private let hold = HoldModifierMonitor()
    let layout: DesktopLayout
    let catalog: AppCatalogCache
    var selected: Int
    var rows: [CGWindowID: SwitcherRow] = [:]
    var windows = DesktopWindows()
    let strip = NSScrollView()
    let tiles = NSView()
    let canvas = NSView()
    let tileSize: CGSize
    let previews = CGPreflightScreenCaptureAccess()
    var loading = false
    override var canBecomeKey: Bool { true }

    private static var installed = Set<BetterShortcuts.Name>()
    var overview: OverviewGrid?
    private var requested = Set<CGWindowID>()

    // Both the global tap and Carbon fallback receive arrangement chords
    // before AppKit. Never let a disabled action fall through to another app.
    static func routeArrangement(_ arrangement: WindowArrangement) -> Bool {
        guard let session else { return false }
        if let overview = session.overview {
            overview.arrange(arrangement)
        } else if let binding = WindowManagement.arrangementByName.first(where: { $0.1 == arrangement }),
                  let shortcut = BetterShortcuts.getShortcut(for: binding.0),
                  let delta = DesktopLayout.arrowStep(keyCode: shortcut.carbonKeyCode) {
            session.move(by: delta)
        }
        return true
    }

    static func uninstall() {
        session?.finish()
        for name in installed { BetterShortcuts.removeHandler(for: name) }
        installed.removeAll()
    }

    static func install(catalog: @escaping () -> AppCatalogCache?) {
        for name in [BetterShortcuts.Name.spaceSwitcher, .windowOverview] {
            if BetterShortcuts.getShortcut(for: name) != nil, !BetterShortcuts.isBoundToReservedTriggerChord(name) {
                if installed.insert(name).inserted { register(name, catalog: catalog) }
            } else if installed.remove(name) != nil {
                BetterShortcuts.removeHandler(for: name)
            }
        }
    }

    private static func register(_ name: BetterShortcuts.Name, catalog: @escaping () -> AppCatalogCache?) {
        BetterShortcuts.onKeyDown(for: name) {
            MainActor.assumeIsolated {
                if let session {
                    if name == .spaceSwitcher { session.move(by: 1) }
                    return
                }
                guard let cache = catalog(), let shortcut = BetterShortcuts.getShortcut(for: name),
                      let layout = PrivateAPI.focusedDesktop(),
                      let screen = SwitcherPanel.screen(forDisplayID: layout.display) else { return }
                let panel = SpacePanel(layout: layout, screen: screen, catalog: cache, fullscreen: name == .windowOverview)
                session = panel
                panel.makeKeyAndOrderFront(nil)
                if cache.hasCompletedFullScan {
                    panel.reload()
                } else {
                    cache.scheduleFullRefresh { [weak panel] in panel?.reload() }
                }
                if let overview = panel.overview {
                    overview.start()
                    return
                }
                panel.hold.onRelease = { [weak panel] in panel?.commit() }
                panel.hold.start(mask: CGEventFlags(rawValue: UInt64(shortcut.modifiers.rawValue))
                    .intersection([.maskCommand, .maskAlternate, .maskControl]), assumeHeld: true)
            }
        }
    }

    private init(layout: DesktopLayout, screen: NSScreen, catalog: AppCatalogCache, fullscreen: Bool) {
        self.layout = layout
        self.catalog = catalog
        selected = layout.current
        let prefs = Preferences.shared
        let width = min(max(148, 240 * CGFloat(prefs.panelScalePercent) / 100), screen.visibleFrame.width - 32)
        tileSize = CGSize(width: width, height: min(width * screen.frame.height / screen.frame.width, screen.visibleFrame.height * 0.6) + 60)
        let total = width * CGFloat(layout.spaces.count)
        let size = fullscreen ? screen.frame.size : CGSize(width: min(total + 24, screen.visibleFrame.width), height: tileSize.height + 24)
        let frame = fullscreen ? screen.frame : CGRect(x: screen.visibleFrame.midX - size.width / 2, y: screen.visibleFrame.midY - size.height / 2, width: size.width, height: size.height)
        super.init(contentRect: frame, styleMask: .nonactivatingPanel, backing: .buffered, defer: false)
        isFloatingPanel = true
        acceptsMouseMovedEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
        level = .popUpMenu
        collectionBehavior = SwitcherPanel.canonicalCollectionBehavior
        isOpaque = false
        backgroundColor = .clear
        isReleasedWhenClosed = false
        if prefs.hideFromScreenSharing { sharingType = .none }
        switch prefs.panelAppearance {
        case .system: break
        case .dark: appearance = NSAppearance(named: .darkAqua)
        case .light: appearance = NSAppearance(named: .aqua)
        }
        let radius = CGFloat(prefs.panelCornerRadius)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = radius
            glass.contentView = canvas
            contentView = glass
        } else {
            let effect = NSVisualEffectView(frame: CGRect(origin: .zero, size: size))
            effect.material = prefs.backdropMaterial.material
            effect.state = .active
            effect.wantsLayer = true
            effect.layer?.cornerRadius = radius
            effect.layer?.masksToBounds = true
            canvas.frame = effect.bounds
            effect.addSubview(canvas)
            contentView = effect
        }
        let safeTop = fullscreen ? screen.safeAreaInsets.top + 52 : 0
        let stripWidth = min(total, size.width - 24)
        strip.frame = CGRect(x: (size.width - stripWidth) / 2, y: size.height - tileSize.height - 12 - safeTop,
                             width: stripWidth, height: tileSize.height)
        strip.drawsBackground = false
        tiles.frame.size = CGSize(width: total, height: tileSize.height)
        strip.documentView = tiles
        canvas.addSubview(strip)
        for i in layout.spaces.indices {
            let tile = DesktopTile(frame: CGRect(origin: CGPoint(x: width * CGFloat(i), y: 0), size: tileSize))
            tile.panel = self
            tile.index = i
            tiles.addSubview(tile)
        }
        if fullscreen { overview = OverviewGrid(panel: self, size: size, top: safeTop) }
        move(by: 0)
        if previews {
            WindowThumbnailCache.shared.setReadyHandler({ [weak self] _ in self?.redraw() }, for: self)
        }
    }

    func reload() {
        guard !loading else { return }
        loading = true
        var options = ShortcutOverride()
        options.spaceScope = .allSpaces
        let config = CatalogFilter.overlay(CatalogFilter.config(), options)
        let list = catalog.rows(orderedBy: [], filter: config)
        let snapshot = Dictionary(list.filter { $0.cgWindowID != 0 && (config.showMinimized || !$0.isMinimized) }.map { ($0.cgWindowID, $0) }, uniquingKeysWith: { first, _ in first })
        let ids = Array(snapshot.keys)
        Task { [weak self] in
            let model = await Task.detached(priority: .userInitiated) { DesktopWindows.read(ids) }.value
            guard let self, Self.session === self else { return }
            loading = false
            rows = snapshot
            windows = model
            overview?.update()
            redraw()
            if previews {
                let spaces = Set(layout.spaces.map(\.id))
                for (id, membership) in model.membership where !spaces.isDisjoint(with: membership) && requested.insert(id).inserted {
                    WindowThumbnailCache.shared.request(wid: id, pixelHeight: 360)
                }
            }
        }
    }

    func redraw() {
        overview?.refreshImages()
        tiles.subviews.forEach { $0.needsDisplay = true }
    }

    func move(by delta: Int) {
        selected = layout.step(selected, by: delta)
        overview?.update()
        tiles.scrollToVisible(tiles.subviews[selected].frame)
        redraw()
    }

    func choose(_ index: Int) {
        if let overview {
            overview.selectSpace(index)
        } else {
            selected = index
            commit()
        }
    }

    func commit() {
        guard Self.session === self else { return }
        finish()
        if selected != layout.current {
            _ = PrivateAPI.switchToSpace(layout.spaces[selected].id, instant: Preferences.shared.instantSpaceSwitch)
        }
    }

    func finish() {
        guard Self.session === self else { return }
        Self.session = nil
        overview?.stop()
        hold.stop()
        if previews { WindowThumbnailCache.shared.setReadyHandler(nil, for: self) }
        orderOut(nil)
    }

    override func resignKey() {
        super.resignKey()
        finish()
    }

    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { return super.sendEvent(event) }
        if let overview {
            if !overview.handle(event) { super.sendEvent(event) }
            return
        }
        switch event.keyCode {
        case 53: finish()
        case 36, 76: commit()
        case 48: move(by: event.modifierFlags.contains(.shift) ? -1 : 1)
        default:
            if let delta = DesktopLayout.arrowStep(keyCode: Int(event.keyCode)) {
                move(by: delta)
            } else if let number = Int(event.charactersIgnoringModifiers ?? ""), (1...9).contains(number), number <= layout.spaces.count {
                choose(number - 1)
            }
        }
    }
}

private final class DesktopTile: NSView {
    weak var panel: SpacePanel?
    var index = 0

    override func mouseDown(with event: NSEvent) { panel?.choose(index) }

    override func draw(_ dirtyRect: NSRect) {
        guard let panel else { return }
        let space = panel.layout.spaces[index]
        let ids = panel.windows.windows(on: space.id)
        let box = bounds.insetBy(dx: 4, dy: 4)
        (panel.selected == index ? NSColor.controlAccentColor.withAlphaComponent(0.45) : .quaternaryLabelColor).setFill()
        NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12).fill()
        let display = CGDisplayBounds(panel.layout.display)
        let area = CGRect(x: 10, y: 54, width: bounds.width - 20, height: bounds.height - 64)
        if panel.previews {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: area).addClip()
            for id in ids.reversed() {
                guard let rect = panel.windows.frames[id], let image = WindowThumbnailCache.shared.image(for: id) else { continue }
                let sx = area.width / display.width
                let sy = area.height / display.height
                image.draw(in: CGRect(x: area.minX + (rect.minX - display.minX) * sx, y: area.minY + (display.maxY - rect.maxY) * sy,
                                      width: rect.width * sx, height: rect.height * sy))
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        var seen = Set<pid_t>()
        let apps = ids.compactMap { panel.rows[$0] }.filter { row in row.pid.map { seen.insert($0).inserted } ?? false }
        let name = space.isDesktop ? String(localized: "Desktop") : apps.first?.appName ?? String(localized: "Spaces")
        let attributes: [NSAttributedString.Key: Any] = [.foregroundColor: NSColor.labelColor, .font: NSFont.systemFont(ofSize: 13, weight: .medium)]
        "\(index + 1)  \(name)".draw(in: CGRect(x: 12, y: 31, width: bounds.width - 24, height: 17), withAttributes: attributes)
        let cap = max(1, min(7, Int((bounds.width - 54) / 22)))
        for (i, app) in apps.prefix(cap).enumerated() {
            app.icon?.draw(in: CGRect(x: 12 + i * 22, y: 9, width: 20, height: 20))
        }
        if apps.count > cap {
            "+\(apps.count - cap)".draw(at: CGPoint(x: 12 + cap * 22, y: 11), withAttributes: attributes)
        }
    }
}
