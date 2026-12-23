import AppKit
import PDFKit
import QuartzCore
import QuillframeCore
import SwiftUI

@MainActor
final class PreviewCommands: ObservableObject {
    enum Action { case zoomIn, zoomOut, fit, next, previous, page(Int) }

    @Published private(set) var currentPage = 0
    @Published private(set) var pageCount = 0
    @Published private(set) var zoomPercent = 100

    private weak var surface: PreviewSurface?
    private(set) var savedViewport = PreviewViewport()
    private var pendingReveal: (ticket: UUID, location: PreviewLocation)?
    var displayedTicket: UUID? { surface?.displayedTicket }

    func reset() {
        pendingReveal = nil
        savedViewport = PreviewViewport()
        surface?.reset()
        report(page: 0, count: 0, scale: 1)
    }

    func requestReveal(_ location: PreviewLocation, for ticket: UUID) {
        // Sync may open a currently hidden preview or arrive before its pixels.
        pendingReveal = (ticket, location)
        surface?.applyReveal()
    }

    func takeReveal(for ticket: UUID) -> PreviewLocation? {
        guard let pendingReveal, pendingReveal.ticket == ticket else { return nil }
        self.pendingReveal = nil
        return pendingReveal.location
    }

    func cancelReveal() { pendingReveal = nil }
    func request(_ action: Action) { surface?.front?.perform(action) }

    func attach(_ view: PreviewSurface) { surface = view }

    func detach(_ view: PreviewSurface) {
        guard surface === view else { return }
        if let viewport = view.front?.viewport { savedViewport = viewport }
        surface = nil
    }

    func report(from view: PreviewSurface) {
        guard surface === view, let front = view.front, let document = front.document else { return }
        report(page: front.pageNumber, count: document.pageCount, scale: front.scaleFactor)
    }

    private func report(page: Int, count: Int, scale: CGFloat) {
        let percent = count > 0 && scale.isFinite ? Int((100 * scale).rounded()) : 100
        if currentPage != page { currentPage = page }
        if pageCount != count { pageCount = count }
        if zoomPercent != percent { zoomPercent = percent }
    }
}

struct PDFCanvas: NSViewRepresentable {
    let snapshot: PDFSnapshot?
    let active: Bool
    let commands: PreviewCommands
    let onSourceClick: (PreviewLocation, UUID) -> Void

    func makeNSView(context: Context) -> PreviewSurface { PreviewSurface(frame: .zero) }

    func updateNSView(_ view: PreviewSurface, context: Context) {
        view.update(snapshot, active: active, commands: commands, onSourceClick: onSourceClick)
    }

    static func dismantleNSView(_ view: PreviewSurface, coordinator: ()) { view.disconnect() }
}

struct PreviewViewport: Equatable {
    var page = 1
    /// Viewport center in unrotated page space, normalized to the media box.
    var center: CGPoint?
    var scale: CGFloat = 1
    var fitting = true
}

@MainActor
final class PreviewPDFView: PDFView, NSGestureRecognizerDelegate {
    static let matte = NSColor(srgbRed: 38 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1)
    var onViewportChange: (() -> Void)?
    var onSourceClick: ((PreviewLocation) -> Void)?
    private var reportScheduled = false
    private var marker: (view: PreviewMarker, page: PDFPage, point: CGPoint)?
    private(set) var preparedPaper: PaperOverlay?
    private var paperScale: CGFloat?
    private var paperPage: Int?
    private var paperClipBounds: NSRect?

    override init(frame: NSRect) {
        super.init(frame: frame)
        displayMode = .singlePageContinuous
        displayDirection = .vertical
        displayBox = .mediaBox
        backgroundColor = Self.matte
        pageBreakMargins = NSEdgeInsets(top: 5.5, left: 0, bottom: 5.5, right: 0)
        pageShadowsEnabled = false
        minScaleFactor = 0.1
        maxScaleFactor = 8
        autoScales = true
        setAccessibilityLabel("Document preview")

        let sourceClick = NSClickGestureRecognizer(target: self, action: #selector(didOptionClick(_:)))
        sourceClick.delegate = self
        addGestureRecognizer(sourceClick)
        for name in [Notification.Name.PDFViewPageChanged, .PDFViewScaleChanged, .PDFViewSelectionChanged] {
            NotificationCenter.default.addObserver(self, selector: #selector(pdfViewChanged(_:)), name: name, object: self)
        }
    }

    required init?(coder: NSCoder) { nil }

    func install(_ prepared: PDFDocument, at viewport: PreviewViewport) {
        // Only called on the non-displayed back buffer.
        document = prepared
        restore(viewport)
        if let clip = documentView?.enclosingScrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipChanged(_:)),
                                                    name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    func restore(_ viewport: PreviewViewport) {
        guard let document, document.pageCount > 0 else { return }
        if autoScales != viewport.fitting { autoScales = viewport.fitting }
        if !viewport.fitting && scaleFactor != viewport.scale { scaleFactor = viewport.scale }
        let page = min(max(1, viewport.page), document.pageCount)
        layoutSubtreeIfNeeded()
        layoutDocumentView()
        if let fraction = viewport.center, let target = document.page(at: page - 1) {
            center(on: fraction, of: target)
        } else {
            goToPageNumber(page)
        }
        layoutSubtreeIfNeeded()
    }

    func paperLayout(backingScale: CGFloat) -> PreviewPreparation.Layout {
        var papers: [PreviewPreparation.Layout.Paper] = []
        if let document {
            // The hidden back buffer's tile tracker may report no visible
            // pages. Resolve the endpoints from layout geometry in that case.
            var pages = visiblePages
            if pages.isEmpty {
                let first = page(for: CGPoint(x: bounds.midX, y: bounds.maxY - 1), nearest: true)
                let last = page(for: CGPoint(x: bounds.midX, y: bounds.minY + 1), nearest: true)
                if let first, let last {
                    let a = document.index(for: first)
                    let b = document.index(for: last)
                    if (0..<document.pageCount).contains(a), (0..<document.pageCount).contains(b) {
                        pages = (min(a, b)...max(a, b)).compactMap { document.page(at: $0) }
                    }
                }
                if pages.isEmpty, let page = currentPage ?? document.page(at: 0) { pages = [page] }
            }
            for page in pages {
                let index = document.index(for: page)
                guard (0..<document.pageCount).contains(index) else { continue }
                let rect = convert(page.bounds(for: displayBox), from: page)
                if rect.intersects(bounds) { papers.append(.init(number: index + 1, frame: rect)) }
            }
        }
        return .init(size: bounds.size, backingScale: backingScale, papers: papers)
    }

    func bridgePaper(with image: CGImage) {
        removePaper()
        let clip = documentView?.enclosingScrollView?.contentView
        let visible = clip.map { convert($0.bounds, from: $0).intersection(bounds) }.flatMap { $0.isEmpty ? nil : $0 } ?? bounds
        let paper = PaperOverlay(frame: visible, image: image,
                                 imageFrame: bounds.offsetBy(dx: -visible.minX, dy: -visible.minY))
        addSubview(paper, positioned: .above, relativeTo: nil)
        // These are the *new* pixels, not a snapshot of the previous typeset.
        // While reading/typing, keep them rather than guessing when the native
        // tiles are ready. The native surface underneath receives all input.
        paperScale = scaleFactor
        paperPage = pageNumber
        paperClipBounds = clip?.bounds
        preparedPaper = paper
    }

    override func mouseDown(with event: NSEvent) {
        removePaper()
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        removePaper()
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        removePaper()
        super.magnify(with: event)
    }

    private func removePaper() {
        guard let preparedPaper else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preparedPaper.removeFromSuperview()
        self.preparedPaper = nil
        paperScale = nil
        paperPage = nil
        paperClipBounds = nil
        CATransaction.commit()
    }

    fileprivate var pageNumber: Int {
        guard let document, document.pageCount > 0 else { return 0 }
        guard let currentPage else { return 1 }
        let index = document.index(for: currentPage)
        return (0..<document.pageCount).contains(index) ? index + 1 : 1
    }

    var viewport: PreviewViewport? {
        guard pageNumber > 0 else { return nil }
        return PreviewViewport(page: pageNumber, center: viewportCenter, scale: scaleFactor, fitting: autoScales)
    }

    private var viewportCenter: CGPoint? {
        guard let page = currentPage, !bounds.isEmpty else { return nil }
        let box = page.bounds(for: displayBox)
        guard !box.isEmpty else { return nil }
        let center: CGPoint
        if let clip = documentView?.enclosingScrollView?.contentView {
            // Use the same viewport for capture and restore. PDFView.bounds can
            // include the scrollbars, unlike the NSClipView's visible paper.
            center = clip.convert(CGPoint(x: clip.bounds.midX, y: clip.bounds.midY), to: self)
        } else {
            center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        let point = convert(center, to: page)
        return CGPoint(x: min(1, max(0, (point.x - box.minX) / box.width)),
                       y: min(1, max(0, (point.y - box.minY) / box.height)))
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { removePaper() }
        super.setFrameSize(newSize)
    }

    @objc private func clipChanged(_ note: Notification) {
        guard let clip = note.object as? NSClipView, let staged = paperClipBounds else { return }
        let now = clip.bounds
        // PDFKit can snap its initial layout to a display pixel after it is
        // ordered. A fractional-point correction should not expose cold tiles.
        if abs(now.minX - staged.minX) > 1 || abs(now.minY - staged.minY) > 1 ||
           abs(now.width - staged.width) > 1 || abs(now.height - staged.height) > 1 { removePaper() }
    }

    @objc private func pdfViewChanged(_ note: Notification) {
        if let paperScale, let paperPage,
           (note.name == .PDFViewSelectionChanged && currentSelection != nil) || abs(scaleFactor - paperScale) > 0.001 || pageNumber != paperPage {
            removePaper()
        }
        guard !reportScheduled else { return }
        reportScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.reportScheduled = false
            self.positionMarker()
            self.onViewportChange?()
        }
    }

    func perform(_ action: PreviewCommands.Action) {
        guard let document, document.pageCount > 0 else { return }
        removePaper()
        switch action {
        case .zoomIn, .zoomOut, .fit:
            let page = currentPage
            let fraction = viewportCenter
            let scale = scaleFactor
            if case .fit = action {
                autoScales = true
            } else {
                autoScales = false
                scaleFactor = if case .zoomIn = action { scale * 1.25 } else { scale / 1.25 }
            }
            if let fraction, let page { center(on: fraction, of: page) }
        case .next: goToPageNumber(pageNumber + 1)
        case .previous: goToPageNumber(pageNumber - 1)
        case .page(let number): goToPageNumber(number)
        }
        positionMarker()
        onViewportChange?()
    }

    private func goToPageNumber(_ requested: Int) {
        guard let document, document.pageCount > 0,
              let page = document.page(at: min(max(1, requested), document.pageCount) - 1) else { return }
        go(to: page)
    }

    private func center(on fraction: CGPoint, of page: PDFPage) {
        let box = page.bounds(for: displayBox)
        center(on: CGPoint(x: box.minX + fraction.x * box.width, y: box.minY + fraction.y * box.height), page: page)
    }

    private func center(on point: CGPoint, page: PDFPage) {
        guard let scroll = documentView?.enclosingScrollView else {
            go(to: CGRect(x: point.x - 8, y: point.y - 8, width: 16, height: 16), on: page)
            return
        }
        if currentPage !== page { go(to: page) }
        let clip = scroll.contentView
        let position = clip.convert(convert(point, from: page), from: self)
        var target = clip.bounds
        target.origin = CGPoint(x: position.x - target.width / 2, y: position.y - target.height / 2)
        clip.scroll(to: clip.constrainBoundsRect(target).origin)
        scroll.reflectScrolledClipView(clip)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        event.type == .leftMouseDown && event.modifierFlags.intersection([.shift, .control, .option, .command]) == .option
            && page(for: convert(event.locationInWindow, from: nil), nearest: false) != nil
    }

    @objc private func didOptionClick(_ sender: NSClickGestureRecognizer) {
        let location = sender.location(in: self)
        guard let document, let page = page(for: location, nearest: false),
              let number = UInt32(exactly: document.index(for: page) + 1), number > 0 else { return }
        let box = page.bounds(for: displayBox)
        let point = convert(location, to: page)
        clearSelection()
        clearMarker()
        onSourceClick?(PreviewLocation(page: number, x: point.x - box.minX, y: box.maxY - point.y))
    }

    func reveal(_ location: PreviewLocation) {
        guard let document, location.page > 0, Int(location.page) <= document.pageCount,
              location.x.isFinite, location.y.isFinite, let page = document.page(at: Int(location.page) - 1) else { return }
        let box = page.bounds(for: displayBox)
        let point = CGPoint(x: box.minX + min(max(location.x, 0), box.width),
                            y: box.maxY - min(max(location.y, 0), box.height))
        removePaper()
        clearSelection()
        center(on: point, page: page)
        clearMarker()
        let view = PreviewMarker(frame: CGRect(x: 0, y: 0, width: 14, height: 14))
        marker = (view, page, point)
        positionMarker()
        onViewportChange?()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.35) { [weak self, weak view] in
            guard let view, self?.marker?.view === view else { return }
            self?.clearMarker()
        }
    }

    private func positionMarker() {
        guard let marker, let documentView else { return }
        let point = documentView.convert(convert(marker.point, from: marker.page), from: self)
        marker.view.setFrameOrigin(CGPoint(x: point.x - marker.view.frame.width / 2, y: point.y - marker.view.frame.height / 2))
        if marker.view.superview !== documentView { documentView.addSubview(marker.view, positioned: .above, relativeTo: nil) }
    }

    func clearMarker() {
        marker?.view.removeFromSuperview()
        marker = nil
    }
}

final class PaperOverlay: NSView {
    let image: CGImage

    init(frame: NSRect, image: CGImage, imageFrame: NSRect) {
        self.image = image
        super.init(frame: frame)
        setAccessibilityElement(false)
        clipsToBounds = true
        wantsLayer = true
        let pixels = CALayer()
        pixels.frame = imageFrame
        pixels.contents = image
        layer?.addSublayer(pixels)
    }

    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private final class PreviewMarker: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        // An unfilled locator leaves the glyph readable and is visually
        // distinct from the filled blue PDF text selection.
        let ring = NSBezierPath(ovalIn: bounds.insetBy(dx: 2, dy: 2))
        NSColor.white.setStroke()
        ring.lineWidth = 3
        ring.stroke()
        NSColor(srgbRed: 0.77, green: 0.29, blue: 0.04, alpha: 1).setStroke()
        ring.lineWidth = 1.5
        ring.stroke()
    }
}
