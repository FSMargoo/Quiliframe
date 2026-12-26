import AppKit
import SwiftUI

/// A separate layer for the immutable paper keeps pointer and pen events from
/// repainting a potentially expensive PDF on both screens at mouse frequency.
final class SlidePaperView: NSView {
    private(set) var page: CGPDFPage?

    func display(_ newPage: CGPDFPage) {
        guard page !== newPage else { return }
        page = newPage
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let page, let context = NSGraphicsContext.current?.cgContext else { return }
        PreviewPreparation.drawPaper(page, in: bounds, context: context)
    }
}

private struct SlidePaper: NSViewRepresentable {
    let page: CGPDFPage

    func makeNSView(context: Context) -> SlidePaperView {
        let paper = SlidePaperView()
        paper.wantsLayer = true
        paper.layerContentsRedrawPolicy = .onSetNeedsDisplay
        return paper
    }

    func updateNSView(_ view: SlidePaperView, context: Context) { view.display(page) }
}

struct SlideSurface: View {
    @ObservedObject var show: SlideShow
    var upcoming = false

    var body: some View {
        let number = show.page + (upcoming ? 1 : 0)
        GeometryReader { proxy in
            if let page = show.document.page(at: number) {
                let size = Self.fit(PreviewPreparation.paperSize(page), inside: proxy.size)
                SlidePaper(page: page)
                    .allowsHitTesting(false)
                    .overlay { marks(number: number) }
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .overlay {
                        if !upcoming {
                            SlideInput(show: show, cursorRadius: show.tool == .eraser ? show.eraserRadius : nil)
                        }
                    }
                    .position(x: proxy.size.width / 2, y: proxy.size.height / 2)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Slide \(number) of \(show.count)")
            }
        }
    }

    static func fit(_ size: CGSize, inside area: CGSize) -> CGSize {
        guard size.width > 0, size.height > 0, area.width > 0, area.height > 0 else { return .zero }
        let factor = min(area.width / size.width, area.height / size.height)
        return CGSize(width: size.width * factor, height: size.height * factor)
    }

    private func marks(number: Int) -> some View {
        let strokes = show.strokes[number, default: []]
        let laser = upcoming ? nil : show.pointer
        return Canvas { context, size in
            func scaled(_ p: CGPoint) -> CGPoint { CGPoint(x: p.x * size.width, y: p.y * size.height) }
            let scale = min(size.width, size.height)
            // Canvas is a transparent overlay above the PDF. Destination-out
            // cuts only earlier marks, including partially overlapped highlights.
            for stroke in strokes {
                guard let start = stroke.points.first else { continue }
                let width: CGFloat
                let shade: GraphicsContext.Shading
                if let radius = stroke.eraseRadius {
                    context.blendMode = .destinationOut
                    width = 2 * scale * radius
                    shade = .color(.black)
                } else {
                    context.blendMode = .normal
                    width = max(1, scale * (stroke.highlighted ? 0.035 : 0.005))
                    shade = .color(stroke.ink.color.opacity(stroke.highlighted ? 0.38 : 1))
                }
                var line = Path()
                line.move(to: scaled(start))
                for point in stroke.points.dropFirst() { line.addLine(to: scaled(point)) }
                if stroke.points.count == 1 {
                    let center = scaled(start)
                    context.fill(Path(ellipseIn: CGRect(x: center.x - width / 2, y: center.y - width / 2,
                                                         width: width, height: width)), with: shade)
                } else {
                    context.stroke(line, with: shade, style: StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round))
                }
            }
            if let laser {
                context.blendMode = .normal
                let center = scaled(laser)
                let r = max(4, scale * 0.009)
                func dot(_ radius: CGFloat) -> Path {
                    Path(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                }
                context.fill(dot(r * 2.2), with: .color(.red.opacity(0.26)))
                context.fill(dot(r), with: .color(.red))
                context.stroke(dot(r), with: .color(.white), lineWidth: max(1, r * 0.2))
            }
        }
        .allowsHitTesting(false)
    }
}

private struct SlideInput: NSViewRepresentable {
    let show: SlideShow
    let cursorRadius: CGFloat?
    func makeNSView(context: Context) -> SlideInputView { SlideInputView() }
    func updateNSView(_ view: SlideInputView, context: Context) {
        view.show = show
        view.cursorRadius = cursorRadius
    }
}

/// Input is confined to the actual page, not the letterbox or toolbar. Flipped
/// coordinates match SwiftUI Canvas, even for differently sized/rotated screens.
final class SlideInputView: NSView {
    weak var show: SlideShow?
    var cursorRadius: CGFloat? {
        didSet { if cursorRadius != oldValue { window?.invalidateCursorRects(for: self) } }
    }
    private var tracking: NSTrackingArea?
    private var pressedPage: Int?
    private var pressedTool: SlideShow.Tool?
    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // A local cursor keeps the size guide off the other display and out of the ink.
    override func resetCursorRects() {
        super.resetCursorRects()
        guard let radius = cursorRadius else { return }
        let side = 2 * radius + 4
        let ring = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let outline = NSBezierPath(ovalIn: rect.insetBy(dx: 2, dy: 2))
            NSColor.black.withAlphaComponent(0.8).setStroke()
            outline.lineWidth = 2.5
            outline.stroke()
            NSColor.white.setStroke()
            outline.lineWidth = 1
            outline.stroke()
            return true
        }
        addCursorRect(visibleRect, cursor: NSCursor(image: ring, hotSpot: CGPoint(x: side / 2, y: side / 2)))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .activeInActiveApp, .mouseMoved, .mouseEnteredAndExited],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    private func point(_ event: NSEvent) -> CGPoint {
        let p = convert(event.locationInWindow, from: nil)
        return CGPoint(x: max(0, min(1, p.x / max(1, bounds.width))), y: max(0, min(1, p.y / max(1, bounds.height))))
    }

    override func mouseDown(with event: NSEvent) {
        guard let show else { return }
        window?.makeFirstResponder(nil)
        if show.clearing != nil { show.cancelClear(); return }
        pressedPage = show.page
        pressedTool = show.tool
        switch show.tool {
        case .navigate: break
        case .pen, .highlighter, .eraser: show.beginStroke(at: point(event), paperSize: bounds.size)
        case .pointer: show.point(at: point(event))
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let show, show.page == pressedPage, show.tool == pressedTool else { return }
        if show.tool == .pointer { show.point(at: point(event)) }
        else { show.continueStroke(at: point(event)) }
    }

    override func mouseUp(with event: NSEvent) {
        defer { pressedPage = nil; pressedTool = nil }
        guard let show, show.page == pressedPage, show.tool == pressedTool else { return }
        if show.tool == .navigate { show.go(to: show.page + 1) }
        if show.tool == .eraser { show.continueStroke(at: point(event)) }
        show.finishStroke()
    }

    override func rightMouseDown(with event: NSEvent) {
        if let show { show.go(to: show.page - 1) }
    }

    override func mouseMoved(with event: NSEvent) { show?.point(at: point(event)) }
    override func mouseExited(with event: NSEvent) { show?.point(at: nil) }
}
