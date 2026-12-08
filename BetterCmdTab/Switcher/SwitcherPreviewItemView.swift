import AppKit

/// alt-tab–style preview tile: a live window thumbnail with the app icon and
/// window title beneath it, plus the type-to-jump letter strip on top. The
/// thumbnail is captured asynchronously by `WindowThumbnailCache`; until it
/// lands (or when Screen Recording is unavailable) the app icon stands in.
@MainActor
final class SwitcherPreviewItemView: NSView, SwitcherItemViewProtocol {
    private let selectionBackdrop = NSView()
    private let thumbContainer = NSView()
    private let imageView = NSImageView()
    private let letterLabel = NSTextField(labelWithString: "")
    private let iconView = NSImageView()
    private let nameLabel = NSTextField(labelWithString: "")
    private let badgePill = NSView()
    private let badgeLabel = NSTextField(labelWithString: "")

    private var metrics: SwitcherMetrics = .baseline
    private var accent: NSColor = .controlAccentColor
    /// Resolved appearance for the current reveal (#74); set in `configure`, read
    /// by render helpers (`applySelection`, title layout) that run outside it.
    private var effective: EffectiveSettings = .defaults
    /// Mirrors `EffectiveSettings.selectionColorKey` so a pooled tile repaints
    /// when the selection color changes. Also keys the letter memo cache.
    private var accentKey: String = ""

    /// Window whose captured frame this tile shows, or nil for tiles that stay
    /// on their app icon (no real window, or a browser tab that isn't the
    /// active one). Also the ready handler / live-tick handle for late captures.
    private(set) var thumbnailKey: CGWindowID?
    private var usesCompactTabIcon = false
    /// The app icon shown while no thumbnail is available — kept so a thumbnail
    /// arriving via `setThumbnail` can be applied without re-reading the row.
    private var placeholderIcon: NSImage?

    var isSelected: Bool = false {
        didSet {
            guard oldValue != isSelected else { return }
            applySelection()
        }
    }

    private let actionBar = HoverActionBar(frame: .zero)
    private var actionsAvailable = false
    var isHovered: Bool = false {
        didSet {
            guard oldValue != isHovered else { return }
            updateHoverBar()
        }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true

        actionBar.isHidden = true

        selectionBackdrop.wantsLayer = true
        selectionBackdrop.layer?.cornerCurve = .continuous
        // Kept on every system, unlike the grid tile's: this plate surrounds an arbitrary
        // window thumbnail rather than a masked icon on glass, so a fill alone can vanish
        // against whatever the window happens to show.
        selectionBackdrop.layer?.borderWidth = 1.5
        selectionBackdrop.isHidden = true
        addSubview(selectionBackdrop)

        thumbContainer.wantsLayer = true
        thumbContainer.layer?.cornerCurve = .continuous
        thumbContainer.layer?.masksToBounds = true
        addSubview(thumbContainer)

        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.imageFrameStyle = .none
        thumbContainer.addSubview(imageView)

        letterLabel.alignment = .center
        letterLabel.lineBreakMode = .byClipping
        letterLabel.maximumNumberOfLines = 1
        letterLabel.usesSingleLineMode = true
        letterLabel.drawsBackground = false
        letterLabel.isBezeled = false
        letterLabel.isEditable = false
        letterLabel.isSelectable = false
        addSubview(letterLabel)

        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.imageFrameStyle = .none
        addSubview(iconView)

        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.maximumNumberOfLines = 1
        nameLabel.usesSingleLineMode = true
        nameLabel.textColor = .secondaryLabelColor
        nameLabel.drawsBackground = false
        nameLabel.isBezeled = false
        nameLabel.isEditable = false
        nameLabel.isSelectable = false
        addSubview(nameLabel)

        // Count badge — sits beside the title (never over the thumbnail).
        badgePill.wantsLayer = true
        badgePill.layer?.cornerCurve = .continuous
        badgePill.layer?.backgroundColor = NSColor.systemRed.cgColor
        badgePill.isHidden = true
        addSubview(badgePill)

        badgeLabel.alignment = .center
        badgeLabel.lineBreakMode = .byClipping
        badgeLabel.maximumNumberOfLines = 1
        badgeLabel.usesSingleLineMode = true
        badgeLabel.textColor = .white
        badgeLabel.drawsBackground = false
        badgeLabel.isBezeled = false
        badgeLabel.isEditable = false
        badgeLabel.isSelectable = false
        badgePill.addSubview(badgeLabel)

        // Last, so the hover bar floats above the thumbnail.
        addSubview(actionBar)

        updateThumbBackground()
        updateSelectionAppearance()
        applyMetrics(metrics)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) not implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateSelectionAppearance()
        updateThumbBackground()
    }

    /// Show the hover bar only over a hovered, actionable row when the feature
    /// (and at least one button) is enabled.
    private func updateHoverBar() {
        let show = isHovered
            && Preferences.shared.hoverActionsEnabled
            && actionsAvailable
            && actionBar.hasAnyEnabledButton
        if !show { actionBar.setHotAction(nil) }
        if actionBar.isHidden == !show { return }
        actionBar.isHidden = !show
        needsLayout = true
    }

    func hoverAction(atWindowPoint point: NSPoint) -> RowAction? {
        guard !actionBar.isHidden else { return nil }
        return actionBar.action(atWindowPoint: point)
    }

    func setHotDot(atWindowPoint point: NSPoint?) {
        guard !actionBar.isHidden else { actionBar.setHotAction(nil); return }
        actionBar.setHotAction(point.flatMap { actionBar.action(atWindowPoint: $0) })
    }

    private func updateSelectionAppearance() {
        // Tinted with the selection color (#185); the rim carries most of the signal
        // here because the thumbnail covers the plate except for its inset margin.
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let plate = Self.selectionPlate(accent, neutral: effective.neutralSelection,
                                        dark: dark, neutralLightFill: 0.10)
        // `.cgColor` snapshots a dynamic color against `NSAppearance.current`, not
        // this view's — and the panel forces its own appearance, so resolve inside it.
        effectiveAppearance.performAsCurrentDrawingAppearance {
            selectionBackdrop.layer?.backgroundColor = plate.fill.cgColor
            selectionBackdrop.layer?.borderColor = plate.rim.cgColor
        }
    }

    private func updateThumbBackground() {
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let base = isDark ? NSColor.white : NSColor.black
        thumbContainer.layer?.backgroundColor = base.withAlphaComponent(isDark ? 0.08 : 0.05).cgColor
    }

    private var currentLabel: String = ""
    private var currentPrefixLength: Int = 0

    /// Horizontal padding a borderless NSTextFieldCell reserves around its text,
    /// beyond the raw glyph bounding box returned by `size(withAttributes:)`. Near
    /// constant (~4–5pt) across font sizes; added to the measured title width so a
    /// title that fits isn't truncated to an ellipsis by the cell's own inset.
    private static let labelCellInset: CGFloat = 5

    func prepareForIdle() {
        // Release the thumbnail and app-icon retains so WindowThumbnailCache /
        // IconCache can evict them; all are re-set by `configure` on reuse.
        // Clearing `thumbnailKey` also stops a late `setThumbnail` callback from
        // painting this pooled tile after it's been parked.
        imageView.image = nil
        iconView.image = nil
        letterLabel.stringValue = ""
        nameLabel.stringValue = ""
        badgeLabel.stringValue = ""
        placeholderIcon = nil
        thumbnailKey = nil
        usesCompactTabIcon = false
        currentLabel = ""
        currentPrefixLength = 0
    }

    /// Last face the font pass ran with — pooled views must re-apply fonts when
    /// the user changes the face pref even though `metrics` is unchanged (#62).
    private var appliedFace: SwitcherFontFace = .system

    func configure(with row: SwitcherRow, label: String, prefixLength: Int, selected: Bool, metrics: SwitcherMetrics, accent: NSColor, effective: EffectiveSettings) {
        self.effective = effective
        // Ellipsis position for long titles (#90). Guarded set — one enum read,
        // no work when unchanged.
        let truncation = effective.titleTruncationMode.lineBreakMode
        if nameLabel.lineBreakMode != truncation {
            nameLabel.lineBreakMode = truncation
        }
        // Font face (#62) is not part of `metrics` and views are pooled across
        // reveals, so track the applied face and re-run the font pass on change.
        let faceChanged = appliedFace != effective.fontFace
        if faceChanged { appliedFace = effective.fontFace }
        if faceChanged || metrics != self.metrics {
            applyMetrics(metrics)
        }
        if accentKey != effective.selectionColorKey {
            self.accent = accent
            accentKey = effective.selectionColorKey
            updateSelectionAppearance()
        }
        currentLabel = label
        currentPrefixLength = prefixLength
        renderLetter()

        let isDialog = row.isSystemDialog
        let icon = isDialog ? SystemSettingsIcon.image : IconCache.icon(for: row)
        placeholderIcon = icon
        iconView.image = icon
        usesCompactTabIcon = row.browserTab != nil
        // "Window title under icon" preference: when off, keep the app icon but
        // drop the title text so the tile is just the thumbnail + icon. Browser
        // tabs always show their tab title (the only thing distinguishing
        // sibling tabs) and a Handoff tile its device. Otherwise the title is
        // gated by "Show window title". When app names are shown they prefix the
        // title ("App — Title", #125); when hidden, windowTitleText keeps a
        // windowless/launch row from re-surfacing the app name as its title.
        let previewTitle = row.previewTitleSlot(showAppNames: effective.showApplicationNames)
        nameLabel.stringValue = (effective.showWindowTitleLabel || row.browserTab != nil || row.handoff != nil) ? previewTitle : ""

        // Dock/notification count badge — shown beside the title, never over the
        // thumbnail. Suppressed for placeholder/dialog/Handoff rows and for browser-tab
        // rows (the count is per-app, so it would repeat identically on every tab).
        let badge = (row.isPlaceholder || isDialog || row.browserTab != nil || row.handoff != nil)
            ? nil
            : DockBadgeReader.shared.badge(forBundleID: row.bundleIdentifier)
        badgeLabel.stringValue = badge ?? ""
        badgePill.isHidden = (badge == nil)

        // Resolve the window id and ask for (or reuse) its live thumbnail. Rows
        // without a real window (windowless apps, launchables, recents, Handoff) keep
        // the app icon as their preview.
        //
        // Prefer the CGWindowID captured at enumeration time: a live resolve off
        // the cache-fed AX element returns 0 once the app invalidated it
        // (Chromium does so aggressively), which painted the app icon even
        // though the window's thumbnail sat in the cache under its real id
        // (#82). The live resolve stays as a fallback for rows whose id didn't
        // land during enumeration.
        //
        // Browser tabs aren't separate windows: every tab of a browser window
        // shares the parent window's id, and a window screenshot only ever shows
        // the *active* tab. So the active tab's tile is the window's own frame —
        // literally the same picture, shared with the collapsed window row — and
        // every other tab tile keeps the app icon, identified by its tab title.
        let rowWindowID = row.cgWindowID != 0
            ? row.cgWindowID
            : (row.window.map { PrivateAPI.cgWindowId(of: $0) } ?? 0)
        let showsWindowFrame = row.browserTab.map {
            $0.isActive && Preferences.shared.browserTabPreviews
        } ?? true
        thumbnailKey = showsWindowFrame && rowWindowID != 0 ? rowWindowID : nil
        if let wid = thumbnailKey {
            let scale = window?.backingScaleFactor ?? 2
            WindowThumbnailCache.shared.request(wid: wid, pixelHeight: metrics.previewThumbHeight * scale)
            imageView.image = WindowThumbnailCache.shared.image(for: wid) ?? icon
        } else {
            imageView.image = icon
        }
        applyImageScaling()
        // A Handoff app has no window here yet, so its icons are dimmed.
        let iconAlpha: CGFloat = row.handoff == nil ? 1 : 0.75
        imageView.alphaValue = iconAlpha
        iconView.alphaValue = iconAlpha
        applyHandoffAccessibility(row)

        // Hover action buttons apply to a real window of a running app.
        actionsAvailable = !isDialog && row.app != nil && row.window != nil
        actionBar.setScale(metrics.scale)
        actionBar.applyEnabledButtons()
        updateHoverBar()

        if isSelected == selected {
            applySelection()
        } else {
            isSelected = selected
        }
        needsLayout = true
    }

    /// Swap in a freshly captured thumbnail (called from the view's ready
    /// handler). Ignores stale callbacks for a tile that has since been reused for
    /// a different window.
    func setThumbnail(_ image: NSImage?, for wid: CGWindowID) {
        guard wid == thumbnailKey else { return }
        imageView.image = image ?? placeholderIcon
        applyImageScaling()
    }

    /// A real capture fills the tile (proportional, letterboxed); the app-icon
    /// placeholder stays small and centered so it doesn't look like a blurry
    /// full-bleed preview.
    private func applyImageScaling() {
        let hasThumb = thumbnailKey.map { WindowThumbnailCache.shared.image(for: $0) != nil } == true
        imageView.imageScaling = hasThumb ? .scaleProportionallyUpOrDown : .scaleProportionallyDown
    }

    private func applyMetrics(_ metrics: SwitcherMetrics) {
        self.metrics = metrics
        letterLabel.font = NSFont.monospacedSystemFont(ofSize: metrics.tileLetterFontSize, weight: .bold)
        nameLabel.font = SwitcherFont.font(ofSize: metrics.previewNameFontSize, weight: .medium, design: effective.fontFace)
        thumbContainer.layer?.cornerRadius = metrics.previewThumbCornerRadius
        selectionBackdrop.layer?.cornerRadius = metrics.previewSelectionCornerRadius
        needsLayout = true
    }

    private func applySelection() {
        selectionBackdrop.isHidden = !isSelected
        nameLabel.textColor = isSelected ? .labelColor : .secondaryLabelColor
        // The selected title brightens to `labelColor`; bolding it is optional so
        // users who dislike the on-select width wobble keep a steady weight (#72).
        let bold = isSelected && effective.boldSelectedLabel
        nameLabel.font = SwitcherFont.font(
            ofSize: metrics.previewNameFontSize,
            weight: bold ? .semibold : .medium,
            design: effective.fontFace
        )
    }

    /// Leading edge of the tight icon+title group inside a tile of width
    /// `tileWidth`, for the chosen alignment (#72). Leading hugs the left edge,
    /// trailing the right, centre splits the slack. Clamped to ≥ 0 so an
    /// over-wide group never starts off-tile.
    static func titleGroupOriginX(alignment: PreviewTitleAlignment, groupWidth: CGFloat, tileWidth: CGFloat) -> CGFloat {
        let slack = max(0, tileWidth - groupWidth)
        switch alignment {
        case .leading: return 0
        case .center: return round(slack / 2)
        case .trailing: return slack
        }
    }

    /// Vertical placement of the three tile bands (#333), in AppKit's bottom-up
    /// coordinates. `.top` swaps the title row and letter strip around the thumbnail.
    /// The first `labelGap` of the label band, next to the thumbnail, is left empty
    /// for the selection plate's overhang; the title row centres in the rest.
    nonisolated static func bandLayout(
        position: PreviewTitlePosition, tileHeight: CGFloat,
        letterArea: CGFloat, thumbHeight: CGFloat, labelArea: CGFloat, labelGap: CGFloat = 0
    ) -> (thumbY: CGFloat, letterMidY: CGFloat, labelMidY: CGFloat) {
        let rowMid = (labelArea - labelGap) / 2
        switch position {
        case .bottom:
            return (tileHeight - letterArea - thumbHeight, tileHeight - letterArea / 2, rowMid)
        case .top:
            return (tileHeight - labelArea - thumbHeight, letterArea / 2, tileHeight - rowMid)
        }
    }

    private func renderLetter() {
        let labelStr = currentLabel.uppercased()
        guard !labelStr.isEmpty else {
            letterLabel.attributedStringValue = NSAttributedString(string: "")
            return
        }
        let font = NSFont.monospacedSystemFont(ofSize: metrics.tileLetterFontSize, weight: .bold)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attr = NSMutableAttributedString(string: labelStr, attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: para,
        ])
        let prefixLen = min(currentPrefixLength, labelStr.count)
        if prefixLen > 0 {
            attr.addAttribute(.foregroundColor, value: accent, range: NSRange(location: 0, length: prefixLen))
        }
        letterLabel.attributedStringValue = attr
    }

    override func layout() {
        super.layout()
        let m = metrics
        let w = bounds.width
        let letterArea = m.previewLetterArea
        let thumbH = m.previewThumbHeight
        let labelAreaH = m.previewLabelArea
        let labelGap = labelAreaH > 0 ? m.previewSelectionInset : 0
        let bands = Self.bandLayout(
            position: effective.previewTitlePosition, tileHeight: bounds.height,
            letterArea: letterArea, thumbHeight: thumbH, labelArea: labelAreaH, labelGap: labelGap
        )

        let thumbRect = NSRect(x: 0, y: bands.thumbY, width: w, height: thumbH)
        thumbContainer.frame = thumbRect
        imageView.frame = thumbContainer.bounds
        selectionBackdrop.frame = thumbRect.insetBy(dx: -m.previewSelectionInset, dy: -m.previewSelectionInset)

        // Letter centered in its strip.
        if letterArea > 0 {
            letterLabel.sizeToFit()
            let lw = ceil(letterLabel.frame.width)
            let lh = ceil(letterLabel.frame.height)
            letterLabel.frame = NSRect(
                x: round((w - lw) / 2),
                y: round(bands.letterMidY - lh / 2),
                width: lw,
                height: lh
            )
        } else {
            letterLabel.frame = .zero
        }

        // Label row: small app icon + window title (+ optional count badge),
        // centered as a group. When both "show app names" and "show window title"
        // are off, previewLabelArea is 0 and the band is omitted entirely.
        if labelAreaH == 0 {
            // No label band: thumbnail-only tile. Collapse the icon/title frames
            // and hide the badge pill outright — with no title to sit beside, a
            // stale badgeLabel frame would otherwise leak count digits into the
            // tile corner (badgeLabel is a child of badgePill, so hiding the pill
            // hides it too).
            iconView.frame = .zero
            nameLabel.frame = .zero
            badgePill.frame = .zero
            badgePill.isHidden = true
        } else {
            let baseIconSize = min(m.previewIconSize, labelAreaH - labelGap)
            let iconSize = usesCompactTabIcon ? floor(baseIconSize * 0.9) : baseIconSize

            // Count badge sits to the right of the title — a small circle, noticeably
            // smaller than the app icon (a notification badge, not an icon-sized
            // disc). The count font shrinks to fit rather than the badge widening into
            // a pill. Reserve its slot so icon + title + badge stay centered together.
            let badgeVisible = !badgePill.isHidden
            let badgeSize = max(9, round(iconSize * 0.62))
            let badgeGap: CGFloat = badgeVisible ? 4 : 0
            let badgeSlot = badgeVisible ? badgeGap + badgeSize : 0

            // Measure the title width with a string-metrics query rather than
            // `nameLabel.sizeToFit()`, which lays out and resizes the whole
            // NSTextField just to read a width that's immediately clamped below.
            // `nameLabel.frame` is set explicitly at the end of this method, so the
            // skipped sizeToFit mutates nothing used.
            //
            // The glyph bounding box is NOT what the field needs to draw, though:
            // the borderless NSTextFieldCell adds a small fixed horizontal inset
            // (~4–5pt total, independent of font size). Sizing the frame to the bare
            // glyph width left the cell ~4pt short and truncated a fitting title to an
            // ellipsis ("ChatGPT" → "ChatG…"). Add the inset back so titles that fit
            // aren't clipped; the outer `min` still clamps to the tile's free width.
            //
            // Measure the heaviest weight the title can ever take (.semibold), never
            // the current one. A selected tile renders semibold via `applySelection`
            // WITHOUT a relayout, and the bold-on-select pref can flip while the panel
            // is open — so keying the measure off the live weight or pref risks a frame
            // sized for .medium clipping a later semibold render. The bold width fits
            // the medium render too (~1pt slack); the outer `min` still clamps to the
            // tile's free width. Constant weight also keeps this off the pref read path.
            // Same face as the render (#62) or the ellipsis math breaks —
            // monospaced faces are wider than the system face at equal size.
            let measureFont = SwitcherFont.font(ofSize: m.previewNameFontSize, weight: .semibold, design: effective.fontFace)
            let textW = (nameLabel.stringValue as NSString).size(withAttributes: [.font: measureFont]).width
            let nameW = min(ceil(textW) + Self.labelCellInset, w - iconSize - 6 - badgeSlot)
            let groupW = iconSize + 4 + nameW + badgeSlot
            let startX = Self.titleGroupOriginX(
                alignment: effective.previewTitleAlignment,
                groupWidth: groupW,
                tileWidth: w
            )
            let rowMidY = bands.labelMidY
            iconView.frame = NSRect(
                x: startX,
                y: round(rowMidY - iconSize / 2),
                width: iconSize,
                height: iconSize
            )
            let nameH = ceil(nameLabel.font?.pointSize ?? m.previewNameFontSize) + 4
            nameLabel.frame = NSRect(
                x: iconView.frame.maxX + 4,
                y: round(rowMidY - nameH / 2),
                width: max(0, nameW),
                height: nameH
            )
            if badgeVisible {
                // Fit the count inside the icon-sized circle: start proportional to
                // the badge, then step the font down until a 1–3 digit count fits.
                var badgeFont = NSFont.systemFont(ofSize: max(7, round(badgeSize * 0.7)), weight: .semibold)
                let avail = badgeSize - 3
                var tw = (badgeLabel.stringValue as NSString).size(withAttributes: [.font: badgeFont]).width
                while tw > avail && badgeFont.pointSize > 7 {
                    badgeFont = NSFont.systemFont(ofSize: badgeFont.pointSize - 1, weight: .semibold)
                    tw = (badgeLabel.stringValue as NSString).size(withAttributes: [.font: badgeFont]).width
                }
                badgeLabel.font = badgeFont
                let bx = nameLabel.frame.maxX + badgeGap
                let by = round(rowMidY - badgeSize / 2)
                badgePill.frame = NSRect(x: bx, y: by, width: badgeSize, height: badgeSize)
                badgePill.layer?.cornerRadius = badgeSize / 2
                badgeLabel.frame = BadgeText.centeredTextFrame(width: badgeSize, height: badgeSize, font: badgeFont)
            }
        }

        if !actionBar.isHidden {
            // Top-left corner of the thumbnail, inset slightly. Matches the
            // macOS window-chrome convention (traffic lights live on the
            // left side of every Mac window).
            let size = actionBar.contentSize
            actionBar.frame = NSRect(
                x: round(thumbRect.minX + 4),
                y: round(thumbRect.maxY - size.height - 4),
                width: size.width,
                height: size.height
            )
        }
    }
}
