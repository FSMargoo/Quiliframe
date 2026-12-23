import AppKit

/// A view inside the editor, not a separate window: the text view keeps its first responder.
@MainActor
final class CompletionPanel: NSView {
    static let rowHeight: CGFloat = 22
    static let margin: CGFloat = 4
    var onChoose: ((Int) -> Void)?
    private(set) var items: [EditorCompletion] = []
    private(set) var selection = 0
    private var firstRow = 0
    private var visibleRows = 0

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        isHidden = true
        setAccessibilityElement(true)
        setAccessibilityRole(.list)
        setAccessibilityLabel("Typst completions")
    }

    required init?(coder: NSCoder) { nil }

    func present(_ items: [EditorCompletion], selection: Int, visibleRows: Int) {
        self.items = items
        self.selection = selection
        self.visibleRows = visibleRows
        firstRow = max(0, min(firstRow, items.count - visibleRows, selection))
        if selection >= firstRow + visibleRows { firstRow = selection - visibleRows + 1 }
        if items.indices.contains(selection) { setAccessibilityValue(items[selection].label) }
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 7, yRadius: 7)
        NSColor(srgbRed: 0.16, green: 0.17, blue: 0.18, alpha: 1).setFill()
        box.fill()
        NSColor(srgbRed: 0.40, green: 0.42, blue: 0.44, alpha: 1).setStroke()
        box.stroke()

        let titleFont = NSFont.monospacedSystemFont(ofSize: 11, weight: .medium)
        let detailFont = NSFont.systemFont(ofSize: 10)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        let detailParagraph = paragraph.mutableCopy() as! NSMutableParagraphStyle
        detailParagraph.alignment = .right
        let attribute: [NSAttributedString.Key: Any] = [.font: titleFont, .foregroundColor: EditorPalette.heading, .paragraphStyle: paragraph]
        let secondary: [NSAttributedString.Key: Any] = [.font: detailFont, .foregroundColor: EditorPalette.text, .paragraphStyle: detailParagraph]
        for index in firstRow..<min(items.count, firstRow + visibleRows) {
            let item = items[index]
            let top = Self.margin + CGFloat(index - firstRow) * Self.rowHeight
            let row = NSRect(x: Self.margin, y: top, width: bounds.width - 2 * Self.margin, height: Self.rowHeight)
            if index == selection {
                EditorPalette.selection.setFill()
                NSBezierPath(roundedRect: row, xRadius: 4, yRadius: 4).fill()
            }
            let content = row.insetBy(dx: 7, dy: 3)
            let detailWidth = bounds.width >= 165 && item.detail?.isEmpty == false ? floor(content.width * 0.41) : 0
            (item.label as NSString).draw(in: NSRect(x: content.minX, y: content.minY + 1,
                                                    width: content.width - detailWidth - (detailWidth > 0 ? 5 : 0), height: content.height),
                                           withAttributes: attribute)
            if let detail = item.detail, detailWidth > 0 {
                (detail as NSString).draw(in: NSRect(x: content.maxX - detailWidth, y: content.minY + 2,
                                                    width: detailWidth, height: content.height), withAttributes: secondary)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard point.y >= Self.margin, point.y < bounds.height - Self.margin else { return }
        let index = firstRow + Int((point.y - Self.margin) / Self.rowHeight)
        if items.indices.contains(index) { onChoose?(index) }
    }
}
