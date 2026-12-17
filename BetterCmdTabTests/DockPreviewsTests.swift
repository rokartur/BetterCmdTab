import CoreGraphics
import Foundation
import Testing
@testable import BetterCmdTab

@Suite("Dock previews")
struct DockPreviewsTests {
    private let screen = CGRect(x: -1440, y: 120, width: 1440, height: 900)

    @Test("Only the three Dock edges qualify, including on an offset display")
    func edge() {
        #expect(DockTarget.nearEdge(CGPoint(x: -1400, y: 500), screen: screen))
        #expect(DockTarget.nearEdge(CGPoint(x: -12, y: 500), screen: screen))
        #expect(DockTarget.nearEdge(CGPoint(x: -700, y: 150), screen: screen))
        #expect(!DockTarget.nearEdge(CGPoint(x: -700, y: 995), screen: screen))
    }

    @Test("Previews stay inside the display and clear the hovered icon")
    func placement() {
        for origin in [CGPoint(x: -1400, y: 120), CGPoint(x: -1440, y: 970), CGPoint(x: -48, y: 500)] {
            let item = DockTarget(url: URL(fileURLWithPath: "/Example.app"),
                                  frame: CGRect(origin: origin, size: CGSize(width: 48, height: 48)))
            let panel = item.panelFrame(size: CGSize(width: 500, height: 200), screen: screen, visible: screen)
            #expect(screen.contains(panel))
            #expect(!panel.intersects(item.frame))
        }
    }
}
