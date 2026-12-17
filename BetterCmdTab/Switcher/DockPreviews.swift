import AppKit
import ApplicationServices

struct DockTarget: Sendable {
    let url: URL
    let frame: CGRect

    static func nearEdge(_ point: CGPoint, screen: CGRect) -> Bool {
        min(point.x - screen.minX, screen.maxX - point.x, point.y - screen.minY) <= 160
    }

    func panelFrame(size: CGSize, screen: CGRect, visible: CGRect) -> CGRect {
        let bottom = frame.midY - screen.minY
        let left = frame.midX - screen.minX
        let right = screen.maxX - frame.midX
        var x = frame.midX - size.width / 2
        var y = frame.midY - size.height / 2
        if bottom <= min(left, right) {
            y = frame.maxY + 6
        } else {
            x = left < right ? frame.maxX + 6 : frame.minX - size.width - 6
        }
        return CGRect(x: max(visible.minX, min(x, visible.maxX - size.width)),
                      y: max(visible.minY, min(y, visible.maxY - size.height)),
                      width: size.width, height: size.height).integral
    }

    static func hit(at point: CGPoint, desktopTop: CGFloat) -> DockTarget? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first?.pid else { return nil }
        let dock = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(dock, 0.1)
        var item: AXUIElement?
        guard AXUIElementCopyElementAtPosition(dock, Float(point.x), Float(desktopTop - point.y), &item) == .success,
              let item else { return nil }
        AXUIElementSetMessagingTimeout(item, 0.1)
        let keys = [kAXSubroleAttribute, kAXURLAttribute, kAXPositionAttribute, kAXSizeAttribute] as CFArray
        var result: CFArray?
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXUIElementCopyMultipleAttributeValues(item, keys, AXCopyMultipleAttributeOptions(rawValue: 0), &result) == .success,
              let values = result as? [AnyObject], values.count == 4,
              values[0] as? String == kAXApplicationDockItemSubrole as String,
              let url = values[1] as? URL, url.isFileURL,
              CFGetTypeID(values[2]) == AXValueGetTypeID(),
              CFGetTypeID(values[3]) == AXValueGetTypeID(),
              AXValueGetValue(values[2] as! AXValue, .cgPoint, &origin),
              AXValueGetValue(values[3] as! AXValue, .cgSize, &size) else { return nil }
        origin.y = desktopTop - origin.y - size.height
        let frame = CGRect(origin: origin, size: size)
        return frame.contains(point) ? DockTarget(url: url, frame: frame) : nil
    }
}

@MainActor
final class DockPreviews: SwitcherViewDelegate {
    private let windows: (URL) -> [SwitcherRow]
    private var rows: [SwitcherRow] = []
    private var monitor: Any?
    private var local: Any?
    private var pending: Task<Void, Never>?
    private var target: DockTarget?
    private var panel: NSPanel?
    private var view: SwitcherView?

    init(windows: @escaping (URL) -> [SwitcherRow]) {
        self.windows = windows
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
        monitor = NSEvent.addGlobalMonitorForEvents(matching: mask) { [weak self] event in
            self?.handle(event)
        }
        local = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            if event.window !== self?.panel { self?.handle(event) }
            return event
        }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let local { NSEvent.removeMonitor(local) }
        dismiss()
    }

    func dismiss() {
        pending?.cancel()
        pending = nil
        guard target != nil else { return }
        target = nil
        rows = []
        panel?.orderOut(nil)
        view?.releaseIdleResources()
        if let view { WindowThumbnailCache.shared.setReadyHandler(nil, for: view) }
    }

    private func handle(_ event: NSEvent) {
        guard event.type == .mouseMoved else { dismiss(); return }
        let point = NSEvent.mouseLocation
        pending?.cancel()
        pending = nil
        if target?.frame.contains(point) == true || (target != nil && panel?.frame.contains(point) == true) { return }
        guard let screen = NSScreen.screens.first(where: { $0.frame.contains(point) }) else { dismiss(); return }
        let nearDock = DockTarget.nearEdge(point, screen: screen.frame)
        // Allow crossing the gap between icon and panel without extending the
        // lifetime of a preview once the pointer moves back into the desktop.
        if !nearDock {
            guard let target, let panel else { return }
            guard target.frame.union(panel.frame).contains(point) else { dismiss(); return }
        }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            if self?.panel?.frame.contains(NSEvent.mouseLocation) == true && self?.target != nil { return }
            guard nearDock, let top = NSScreen.screens.first?.frame.maxY else {
                self?.dismiss()
                return
            }
            let hit = await Task.detached(priority: .utility) { DockTarget.hit(at: point, desktopTop: top) }.value
            guard !Task.isCancelled, let self else { return }
            guard let hit, hit.frame.contains(NSEvent.mouseLocation) else { dismiss(); return }
            show(hit, on: screen)
        }
    }

    private func show(_ hit: DockTarget, on screen: NSScreen) {
        let windows = windows(hit.url)
        guard !windows.isEmpty else { dismiss(); return }
        let panel = panel ?? NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        let view = view ?? SwitcherView(frame: .zero, allowsWindowCapture: true, showsHoverActions: false)
        if self.panel == nil {
            self.panel = panel
            self.view = view
            panel.contentView = view
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.level = .popUpMenu
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.acceptsMouseMovedEvents = true
            view.delegate = self
        }
        view.dockScreen = screen
        panel.sharingType = Preferences.shared.hideFromScreenSharing ? .none : .readOnly
        rows = windows
        target = hit
        var settings = EffectiveSettings.defaults
        settings.showApplicationNames = false
        settings.showWindowTitleLabel = true
        settings.showUnreadBadges = false
        settings.letterHintsEnabled = false
        let metrics = SwitcherMetrics.forScale(SwitcherMetrics.scale(forPercent: settings.panelScalePercent),
                                              layoutMode: .windowPreview, fontScale: settings.fontScale.multiplier,
                                              letterHints: false, showAppNames: false, showWindowTitles: true)
        view.configure(rows: rows, labels: [], selectedIndex: -1, metrics: metrics, effective: settings)
        panel.setFrame(hit.panelFrame(size: view.intrinsicContentSize, screen: screen.frame, visible: screen.visibleFrame), display: true)
        panel.orderFrontRegardless()
    }

    func switcherViewDidClick(index: Int) {
        guard rows.indices.contains(index) else { return }
        let row = rows[index]
        dismiss()
        guard row.app?.isTerminated == false else { return }
        Activator.activate(row) {}
    }

    func switcherViewDidHover(index: Int) { view?.setSelectedIndex(index) }
    func switcherViewDidInvokeAction(_ action: RowAction, atIndex index: Int) {}
    func switcherViewDidSelectTab(_ index: Int) {}
    func switcherViewDidHoverTab(_ index: Int) {}
}
