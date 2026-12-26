import AppKit

/// An editor-local, non-interactive overlay. Never puts a panel between the IME and its client.
@MainActor
final class InputIndicator: NSView {
    private(set) var title = ""
    private var expiry: Task<Void, Never>?
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        isHidden = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    func hide() {
        expiry?.cancel()
        expiry = nil
        title = ""
        layer?.removeAnimation(forKey: "fade")
        isHidden = true
    }

    func show(source: String?, math: Bool, briefly: Bool) {
        let label = [math ? "ƒ" : nil, source].compactMap { $0 }.joined(separator: " ")
        guard !label.isEmpty else { hide(); return }
        hide()
        title = label
        needsDisplay = true
        if briefly {
            if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 1
                fade.toValue = 0
                fade.beginTime = CACurrentMediaTime() + 0.70
                fade.duration = 0.14
                fade.fillMode = .forwards
                fade.isRemovedOnCompletion = false
                layer?.add(fade, forKey: "fade")
            }
            let deadline = ContinuousClock.now + .milliseconds(840)
            expiry = Task { [weak self] in
                try? await Task.sleep(until: deadline, clock: .continuous)
                if !Task.isCancelled { self?.hide() }
            }
        }
    }

    func place(in surface: EditorSurface, at caret: Int) {
        let text = surface.textView
        guard let window = surface.window, !title.isEmpty,
              caret <= surface.layoutManager.firstUnlaidCharacterIndex() else { isHidden = true; return }
        let room = surface.convert(text.visibleRect, from: text).intersection(surface.visibleRect)
        let screen = text.firstRect(forCharacterRange: NSRange(location: caret, length: 0), actualRange: nil)
        let cursor = surface.convert(window.convertFromScreen(screen), from: nil)
        guard cursor.height > 0, room.intersects(cursor.insetBy(dx: -1, dy: 0)) else { isHidden = true; return }

        // Only inspect already laid-out fragments within one badge height of the insertion line.
        let size = NSSize(width: title.count == 1 ? 21 : 31, height: 17)
        let band = NSRect(x: room.minX, y: cursor.minY - 22, width: room.width, height: cursor.height + 44)
        let origin = text.textContainerOrigin
        let box = text.convert(band, from: surface).offsetBy(dx: -origin.x, dy: -origin.y)
        let layout = surface.layoutManager
        let glyphs = layout.glyphRange(forBoundingRectWithoutAdditionalLayout: box, in: surface.textContainer)
        var occupied = [cursor.insetBy(dx: -3, dy: 0)]
        if !surface.completions.panel.isHidden { occupied.append(surface.completions.panel.frame) }
        if glyphs.length > 0 {
            layout.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
                if !used.isEmpty {
                    occupied.append(surface.convert(used.offsetBy(dx: origin.x, dy: origin.y), from: text).insetBy(dx: -2, dy: 0))
                }
            }
        }
        // Prefer a clear space just above the caret. In a dense paragraph use the gutter
        // rather than obscure text, selections, or completion rows.
        let inset = room.insetBy(dx: 2, dy: 2)
        let x = min(cursor.minX + 5, inset.maxX - size.width)
        var best: NSRect?
        for y in [cursor.minY - size.height - 3, cursor.maxY + 3, cursor.midY - size.height / 2] {
            var candidate = NSRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
            for rect in occupied where candidate.intersects(rect) { candidate.origin.x = ceil(rect.maxX + 3) }
            guard inset.contains(candidate), !occupied.contains(where: { $0.intersects(candidate) }) else { continue }
            if candidate.minX < (best?.minX ?? .infinity) { best = candidate }
        }
        if let best { frame = best }
        else {
            let height = min(size.height, cursor.height)
            guard room.minX >= 26, height >= 12 else { isHidden = true; return }
            frame = NSRect(x: 1, y: (cursor.midY - height / 2).rounded(), width: room.minX - 3, height: height)
        }
        isHidden = false
    }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 5, yRadius: 5)
        let opaque = NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        NSColor(srgbRed: 0.24, green: 0.26, blue: 0.29, alpha: opaque ? 1 : 0.94).setFill()
        box.fill()
        NSColor.white.withAlphaComponent(0.15).setStroke()
        box.lineWidth = 0.6
        box.stroke()
        let pointSize: CGFloat = bounds.width < 28 && title.count > 1 ? 9 : 10.5
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: pointSize, weight: .semibold),
                                                         .foregroundColor: EditorPalette.heading]
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2),
                                 withAttributes: attributes)
    }
}
