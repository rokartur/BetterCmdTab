import AppKit
import CoreGraphics
import Testing
@testable import BetterCmdTab

@Suite("Adaptive preview layout")
struct AdaptivePreviewLayoutTests {
    @Test func windowSizesDriveWidthWithBoundsAndFallback() {
        let sizes: [CGSize?] = [
            CGSize(width: 900, height: 1200),
            CGSize(width: 1200, height: 1200),
            CGSize(width: 2400, height: 1200),
            CGSize(width: 4800, height: 1200),
            .zero,
            nil,
            CGSize(width: CGFloat.infinity, height: .infinity),
        ]
        let ratios = sizes.map { SwitcherView.previewAspectRatio(for: $0) }
        let fit = SwitcherView.fitAdaptivePreviewRows(
            ratios, thumbnailHeight: 130, gap: 12, maxWidth: 300, columnCap: 0
        )
        #expect(fit.widths == [98, 130, 260, 300, 208, 208, 208])
        #expect(fit.rows.map(\.indices) == [0..<2, 2..<3, 3..<4, 4..<5, 5..<6, 6..<7])
        #expect(fit.rows.map(\.width) == [240, 260, 300, 208, 208, 208])
    }

    @Test func ultrawideStopsAtTheClamp() {
        #expect(SwitcherView.previewAspectRatio(for: CGSize(width: 5120, height: 1440)) == 3.2)
        #expect(SwitcherView.previewAspectRatio(for: CGSize(width: 400, height: 1200)) == 0.6)
    }

    @Test func wrapsAtColumnCapEvenWhenMoreTilesFit() {
        let fit = SwitcherView.fitAdaptivePreviewRows(
            [1, 2, 1], thumbnailHeight: 100, gap: 10, maxWidth: 500, columnCap: 2
        )
        #expect(fit.rows.map(\.indices) == [0..<2, 2..<3])
        #expect(fit.rows.map(\.width) == [310, 100])
    }

    // Tile 200 high: letter strip 20, thumbnail 150, title row 30.
    @Test func titleOnTopSwapsTitleRowAndLetterStrip() {
        let bottom = SwitcherPreviewItemView.bandLayout(
            position: .bottom, tileHeight: 200, letterArea: 20, thumbHeight: 150, labelArea: 30
        )
        #expect(bottom == (thumbY: 30, letterMidY: 190, labelMidY: 15))
        let top = SwitcherPreviewItemView.bandLayout(
            position: .top, tileHeight: 200, letterArea: 20, thumbHeight: 150, labelArea: 30
        )
        #expect(top == (thumbY: 20, letterMidY: 10, labelMidY: 185))
    }

    // Same tile, with 4pt of the title band kept clear for the selection plate
    // (the selected plate used to overlap the title row): the row centres in the
    // 26pt away from the thumbnail, and the thumbnail itself doesn't move.
    @Test func titleRowClearsSelectionPlateGap() {
        let bottom = SwitcherPreviewItemView.bandLayout(
            position: .bottom, tileHeight: 200, letterArea: 20, thumbHeight: 150, labelArea: 30, labelGap: 4
        )
        #expect(bottom == (thumbY: 30, letterMidY: 190, labelMidY: 13))
        let top = SwitcherPreviewItemView.bandLayout(
            position: .top, tileHeight: 200, letterArea: 20, thumbHeight: 150, labelArea: 30, labelGap: 4
        )
        #expect(top == (thumbY: 20, letterMidY: 10, labelMidY: 187))
    }

    @Test func previewLabelBandReservesSelectionInset() {
        // At Extra Small the title row needs all 25 pt, plus 5 pt for the plate.
        let m = SwitcherMetrics.forScale(1.5, layoutMode: .windowPreview, fontScale: 0.7)
        #expect(m.previewSelectionInset == 5)
        #expect(m.previewLabelArea - m.previewSelectionInset == 25)
        let hidden = SwitcherMetrics.forScale(1.5, layoutMode: .windowPreview, showWindowTitles: false)
        #expect(hidden.previewLabelArea == 0)
    }
}

@Suite("Window thumbnail cache")
struct WindowThumbnailCacheTests {
    private func makeTestImage(filled: Bool) -> CGImage? {
        let size = 32
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: size,
            height: size,
            bitsPerComponent: 8,
            bytesPerRow: size * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        ) else { return nil }
        if filled {
            ctx.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.9, alpha: 1.0))
            ctx.fill(CGRect(x: 4, y: 4, width: 8, height: 8))
        }
        return ctx.makeImage()
    }

    @Test func transparentCaptureIsVisuallyEmpty() throws {
        let empty = try #require(makeTestImage(filled: false))
        #expect(WindowThumbnailCache.isVisuallyEmpty(empty))
    }

    @Test func nonTransparentCaptureIsNotVisuallyEmpty() throws {
        let visible = try #require(makeTestImage(filled: true))
        #expect(!WindowThumbnailCache.isVisuallyEmpty(visible))
    }

    @Test func lruRetainsCachedFrameUntilReplaced() {
        var lru = ThumbnailLRU(countLimit: 4, costLimit: 1024 * 1024)
        let image = NSImage(size: NSSize(width: 64, height: 64))
        let wid: CGWindowID = 4242
        lru.set(image, cost: 64 * 64 * 4, capturedAt: Date(), for: wid)
        #expect(lru.image(for: wid) === image)
        #expect(lru.count == 1)
    }
}
