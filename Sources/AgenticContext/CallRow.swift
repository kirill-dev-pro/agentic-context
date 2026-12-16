import AppKit

/// A recent call in the menu: its title, the line under it and, at the end, a folder button
/// that opens the call's folder. A menu item has no room for a control, so the row is the
/// item's view and draws what the menu draws for its own items: the highlight under the
/// pointer and the text in white on it. A click on the row is the item's action.
final class CallRow: NSView {
    private let title = NSTextField(labelWithString: "")
    private let subtitle = NSTextField(labelWithString: "")
    private let folder = FolderButton()
    private let highlight = NSVisualEffectView()
    private let showFolder: () -> Void

    /// The menu's own measures, taken from its items on macOS 27: the highlight 5 pt in from
    /// the menu's edges with 7 pt corners, the text 30.5 pt in (after the column for check
    /// marks), rows of 24 pt, 36 with a second line.
    private static let inset: CGFloat = 5
    private static let leading: CGFloat = 28 // the labels' own 2.5 pt make 30.5
    private static let button: CGFloat = 22
    private static let gap: CGFloat = 10

    init(title: String, subtitle: String?, toolTip: String?, showFolder: @escaping () -> Void) {
        self.showFolder = showFolder
        let height: CGFloat = subtitle == nil ? 24 : 36
        super.init(frame: NSRect(x: 0, y: 0, width: 0, height: height))
        autoresizingMask = .width
        self.toolTip = toolTip

        highlight.material = .selection
        highlight.state = .active
        highlight.isEmphasized = true
        highlight.blendingMode = .behindWindow
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 7
        highlight.layer?.masksToBounds = true
        highlight.isHidden = true
        addSubview(highlight)

        for (label, text, size) in [(self.title, title, CGFloat(0)), (self.subtitle, subtitle ?? "", NSFont.smallSystemFontSize)] {
            label.stringValue = text
            label.font = .menuFont(ofSize: size)
            label.lineBreakMode = .byTruncatingTail
            label.cell?.truncatesLastVisibleLine = true
            addSubview(label)
        }
        self.subtitle.textColor = .secondaryLabelColor
        self.subtitle.isHidden = subtitle == nil

        folder.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Open Folder")
        folder.toolTip = "Open the call’s folder"
        folder.target = self
        folder.action = #selector(openFolder)
        addSubview(folder)

        let text = max(self.title.fittingSize.width, subtitle == nil ? 0 : self.subtitle.fittingSize.width)
        frame.size.width = Self.leading + text + Self.gap + Self.button + Self.inset + 6
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        highlight.frame = bounds.insetBy(dx: Self.inset, dy: 0)
        folder.frame = NSRect(x: bounds.maxX - Self.inset - 6 - Self.button, y: (bounds.height - Self.button) / 2,
                              width: Self.button, height: Self.button)
        let width = folder.frame.minX - Self.gap - Self.leading
        let titleHeight = title.fittingSize.height
        if subtitle.isHidden {
            title.frame = NSRect(x: Self.leading, y: (bounds.height - titleHeight) / 2, width: width, height: titleHeight)
        } else {
            let subtitleHeight = subtitle.fittingSize.height
            let top = (bounds.height - titleHeight - subtitleHeight) / 2
            title.frame = NSRect(x: Self.leading, y: top, width: width, height: titleHeight)
            subtitle.frame = NSRect(x: Self.leading, y: top + titleHeight, width: width, height: subtitleHeight)
        }
    }

    /// The menu marks the item highlighted and redraws its view.
    override func viewWillDraw() {
        let lit = enclosingMenuItem?.isHighlighted == true
        if highlight.isHidden == lit {
            highlight.isHidden = !lit
            title.textColor = lit ? .selectedMenuItemTextColor : .labelColor
            subtitle.textColor = lit ? .selectedMenuItemTextColor : .secondaryLabelColor
            folder.lit = lit
            // Return reaches a view only as its window's first responder; taking it
            // only while lit keeps the menu from lighting the first call when it opens.
            takesKeys = lit
            if lit, window?.firstResponder !== self {
                window?.makeFirstResponder(self)
            } else if !lit, window?.firstResponder === self {
                window?.makeFirstResponder(nil)
            }
        }
        super.viewWillDraw()
    }

    override func mouseUp(with event: NSEvent) {
        choose()
    }

    private var takesKeys = false
    override var acceptsFirstResponder: Bool { takesKeys }

    /// Return, Enter or Space on the lit row is the click; arrows and the rest go on to the menu.
    override func keyDown(with event: NSEvent) {
        if takesKeys, [36, 76, 49].contains(event.keyCode) { choose() } else { super.keyDown(with: event) }
    }

    private func choose() {
        guard let item = enclosingMenuItem, let menu = item.menu else { return }
        menu.cancelTracking()
        menu.performActionForItem(at: menu.index(of: item))
    }

    @objc private func openFolder() {
        enclosingMenuItem?.menu?.cancelTracking()
        showFolder()
    }
}

/// The folder button: the symbol in the text's colour, and a rounded backdrop while the
/// pointer is on it, so it reads as a target of its own within the highlighted row.
private final class FolderButton: NSButton {
    var lit = false { didSet { update() } }
    private var hovered = false { didSet { update() } }

    init() {
        super.init(frame: .zero)
        isBordered = false
        imagePosition = .imageOnly
        imageScaling = .scaleNone
        symbolConfiguration = .init(pointSize: 13, weight: .regular)
        wantsLayer = true
        layer?.cornerRadius = 5
        update()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseEntered(with event: NSEvent) { hovered = true }
    override func mouseExited(with event: NSEvent) { hovered = false }

    private func update() {
        contentTintColor = lit ? .selectedMenuItemTextColor : .secondaryLabelColor
        layer?.backgroundColor = hovered ? (lit ? NSColor.white.withAlphaComponent(0.25) : NSColor.labelColor.withAlphaComponent(0.1)).cgColor : nil
    }
}
