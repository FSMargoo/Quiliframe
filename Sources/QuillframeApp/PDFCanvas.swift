import AppKit
import Observation
import PDFKit
import QuartzCore
import QuillframeCore
import SwiftUI

@MainActor
@Observable
final class PreviewCommands {
    enum Action { case zoomIn, zoomOut, fit, next, previous, page(Int) }

    private(set) var currentPage = 0
    private(set) var pageCount = 0
    private(set) var zoomPercent = 100
    private(set) var isPickingSource = false

    @ObservationIgnored private weak var surface: PreviewSurface?
    @ObservationIgnored private(set) var savedViewport = PreviewViewport()
    struct Reveal {
        let id = UUID()
        let ticket: UUID
        let location: PreviewLocation
        let followsEditor: Bool
    }

    @ObservationIgnored private var pendingReveal: Reveal?
    @ObservationIgnored private(set) var interactionRevision: UInt64 = 0
    private(set) var displayedTicket: UUID?

    func reset() {
        pendingReveal = nil
        interactionRevision &+= 1
        savedViewport = PreviewViewport()
        cancelSourcePicking()
        surface?.reset()
        displayedTicket = nil
        report(page: 0, count: 0, scale: 1)
    }

    func beginSourcePicking() {
        guard !isPickingSource, let displayedTicket, surface?.displayedTicket == displayedTicket else { return }
        userNavigated()
        isPickingSource = true
    }

    func cancelSourcePicking() {
        if isPickingSource { isPickingSource = false }
    }

    func requestReveal(_ location: PreviewLocation, for ticket: UUID, followsEditor: Bool = false) {
        // Explicit sync may open a hidden preview. Either request can arrive
        // before the matching revision's pixels, but only the latest applies.
        if followsEditor, pendingReveal?.followsEditor == false { return }
        pendingReveal = Reveal(ticket: ticket, location: location, followsEditor: followsEditor)
        surface?.applyReveal()
    }

    func reveal(for ticket: UUID) -> Reveal? { pendingReveal?.ticket == ticket ? pendingReveal : nil }

    func consume(_ reveal: Reveal) {
        if pendingReveal?.id == reveal.id { pendingReveal = nil }
    }

    func cancelReveal() { pendingReveal = nil }
    func cancelFollow() {
        if pendingReveal?.followsEditor == true { pendingReveal = nil }
    }

    func userNavigated() {
        interactionRevision &+= 1
        cancelFollow()
    }

    func request(_ action: Action) {
        userNavigated()
        surface?.front?.perform(action)
    }

    func attach(_ view: PreviewSurface) { surface = view }

    func detach(_ view: PreviewSurface) {
        guard surface === view else { return }
        if let viewport = view.front?.viewport { savedViewport = viewport }
        surface = nil
        // Dismantling can run during SwiftUI's view update. Publish the cleared
        // ticket only after it, and only if a replacement did not reattach.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.surface == nil else { return }
            self.cancelSourcePicking()
            if self.displayedTicket != nil { self.displayedTicket = nil }
        }
    }

    func report(from view: PreviewSurface) {
        guard surface === view, let front = view.front, let document = front.document else { return }
        if displayedTicket != view.displayedTicket {
            cancelSourcePicking()
            displayedTicket = view.displayedTicket
        }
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
    /// The pane's center relative to its nearest page. Fractions can be outside
    /// [0, 1] when the center is in an inter-page gap or beside a narrow page.
    var center: CGPoint?
    var scale: CGFloat = 1
    var fitting = true
}

@MainActor
final class PreviewPDFView: PDFView, NSGestureRecognizerDelegate {
    static let matte = NSColor(srgbRed: 38 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1)
    var onViewportChange: (() -> Void)?
    var onUserNavigation: (() -> Void)?
    var sourceClickState: (() -> (ticket: UUID, armed: Bool)?)?
    var onSourceClick: ((PreviewLocation, UUID) -> Void)?
    private var pendingSourceClick: (ticket: UUID, requiresArmed: Bool)?
    private(set) var isUserNavigating = false
    private var liveScroll = false
    private var liveMagnify = false
    private var reportScheduled = false
    private var marker: (view: PreviewMarker, page: PDFPage, point: CGPoint)?
    private(set) var preparedPaper: PaperOverlay?
    private var paperScale: CGFloat?
    private var paperClipBounds: NSRect?
    private var fitting: Bool {
        // On macOS the inner scroll view can magnify without changing
        // PDFKit's autoScales flag. Preserve the actual user scale in that case.
        autoScales && abs(scaleFactor - scaleFactorForSizeToFit) < 0.001
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        // A Typst proof is read-only. On macOS 26 PDFView observes its own
        // visible-page changes to run Vision form detection for every new PDF.
        // Those jobs outlive the view and can exhaust the dispatch pool. Opt
        // out before assigning a document, just for this observer and sender.
        // Other observers and our clip/scale/selection tracking stay active.
        NotificationCenter.default.removeObserver(self, name: .PDFViewVisiblePagesChanged, object: self)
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

        let sourceClick = NSClickGestureRecognizer(target: self, action: #selector(didPickSource(_:)))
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
        if let scroll = documentView?.enclosingScrollView {
            let clip = scroll.contentView
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(clipChanged(_:)),
                                                    name: NSView.boundsDidChangeNotification, object: clip)
            for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification,
                         NSScrollView.willStartLiveMagnifyNotification, NSScrollView.didEndLiveMagnifyNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(liveNavigation(_:)), name: name, object: scroll)
            }
        }
    }

    // The window server or a pending AppKit event may still retain a removed
    // view. Release its raster, source callbacks and PDF at the handoff.
    func retire() {
        onViewportChange = nil
        onUserNavigation = nil
        sourceClickState = nil
        onSourceClick = nil
        pendingSourceClick = nil
        removeFromSuperview()
        clearMarker()
        removePaper()
        document = nil
    }

    func restore(_ viewport: PreviewViewport) {
        guard let document, document.pageCount > 0 else { return }
        if viewport.fitting {
            if autoScales && !fitting { autoScales = false }
            if !autoScales { autoScales = true }
        } else {
            if autoScales { autoScales = false }
            if abs(scaleFactor - viewport.scale) > 0.000001 { scaleFactor = viewport.scale }
        }
        settleLayout()
        let page = min(max(1, viewport.page), document.pageCount)
        if let fraction = viewport.center, let target = document.page(at: page - 1) {
            center(on: fraction, of: target)
        } else {
            goToPageNumber(page)
        }
    }

    private func settleLayout() {
        layoutDocumentView()
        layoutSubtreeIfNeeded()
    }

    func paperLayout(backingScale: CGFloat) -> PreviewPreparation.Layout {
        var papers: [PreviewPreparation.Layout.Paper] = []
        if let document {
            // Native visiblePages can still describe the layout before a
            // back-buffer scroll. Derive the visible page rows from geometry.
            let visible = visiblePaperRect
            let rowX = documentView.map { convert($0.bounds, from: $0).midX } ?? visible.midX
            let first = page(for: CGPoint(x: rowX, y: visible.maxY), nearest: true)
            let last = page(for: CGPoint(x: rowX, y: visible.minY), nearest: true)
            var pages = visiblePages
            if let first, let last {
                let a = document.index(for: first)
                let b = document.index(for: last)
                if (0..<document.pageCount).contains(a), (0..<document.pageCount).contains(b) {
                    pages = (min(a, b)...max(a, b)).compactMap { document.page(at: $0) }
                }
            }
            if pages.isEmpty, let page = currentPage ?? document.page(at: 0) { pages = [page] }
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
        let visible = visiblePaperRect
        let paper = PaperOverlay(frame: visible, image: image,
                                 imageFrame: bounds.offsetBy(dx: -visible.minX, dy: -visible.minY))
        addSubview(paper, positioned: .above, relativeTo: nil)
        // These are the *new* pixels, not a snapshot of the previous typeset.
        // While reading/typing, keep them rather than guessing when the native
        // tiles are ready. The native surface underneath receives all input.
        paperScale = scaleFactor
        paperClipBounds = clip?.bounds
        preparedPaper = paper
    }

    override func mouseDown(with event: NSEvent) {
        noteUserNavigation()
        super.mouseDown(with: event)
    }

    override func scrollWheel(with event: NSEvent) {
        noteUserNavigation()
        super.scrollWheel(with: event)
    }

    override func magnify(with event: NSEvent) {
        noteUserNavigation()
        super.magnify(with: event)
    }

    override func smartMagnify(with event: NSEvent) {
        noteUserNavigation()
        super.smartMagnify(with: event)
    }

    @objc private func liveNavigation(_ note: Notification) {
        switch note.name {
        case NSScrollView.willStartLiveScrollNotification: liveScroll = true
        case NSScrollView.didLiveScrollNotification:
            noteUserNavigation()
            return
        case NSScrollView.didEndLiveScrollNotification: liveScroll = false
        case NSScrollView.willStartLiveMagnifyNotification: liveMagnify = true
        case NSScrollView.didEndLiveMagnifyNotification: liveMagnify = false
        default: return
        }
        isUserNavigating = liveScroll || liveMagnify
        if isUserNavigating { noteUserNavigation() }
        onViewportChange?()
    }

    private func noteUserNavigation() {
        removePaper()
        onUserNavigation?()
    }

    private func removePaper() {
        guard let preparedPaper else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        preparedPaper.removeFromSuperview()
        self.preparedPaper = nil
        paperScale = nil
        paperClipBounds = nil
        CATransaction.commit()
    }

    fileprivate var pageNumber: Int { viewportPage?.number ?? ((document?.pageCount ?? 0) > 0 ? 1 : 0) }

    private var viewportPage: (page: PDFPage, number: Int)? {
        guard let document, document.pageCount > 0 else { return nil }
        let rowX = documentView.map { convert($0.bounds, from: $0).midX } ?? bounds.midX
        // Direct clip scrolling does not always refresh PDFKit.currentPage
        // synchronously, particularly on the hidden replacement view.
        guard let page = page(for: CGPoint(x: rowX, y: bounds.midY), nearest: true) ?? currentPage else { return nil }
        let index = document.index(for: page)
        return (0..<document.pageCount).contains(index) ? (page, index + 1) : nil
    }

    var viewport: PreviewViewport? {
        guard let document, document.pageCount > 0 else { return nil }
        guard let anchor = viewportPage else { return PreviewViewport(scale: scaleFactor, fitting: fitting) }
        let box = anchor.page.bounds(for: displayBox)
        // Use a fixed reference point in the pane, not the clip midpoint.
        // PDFKit can choose a different scroller style on a fresh scroll view.
        let point = convert(CGPoint(x: bounds.midX, y: bounds.midY), to: anchor.page)
        let fraction: CGPoint? = box.isEmpty || !point.x.isFinite || !point.y.isFinite ? nil :
            CGPoint(x: (point.x - box.minX) / box.width, y: (point.y - box.minY) / box.height)
        return PreviewViewport(page: anchor.number, center: fraction, scale: scaleFactor, fitting: fitting)
    }

    var visiblePaperRect: CGRect {
        if let clip = documentView?.enclosingScrollView?.contentView {
            let visible = convert(clip.bounds, from: clip).intersection(bounds)
            if !visible.isEmpty { return visible }
        }
        return bounds
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { removePaper() }
        super.setFrameSize(newSize)
    }

    @objc private func clipChanged(_ note: Notification) {
        guard let clip = note.object as? NSClipView else { return }
        if let staged = paperClipBounds {
            let now = clip.bounds
            // PDFKit can snap its initial layout to a display pixel after it
            // is ordered. A fractional correction should not expose cold tiles.
            let limit = 1 / max(scaleFactor, 0.1)
            if abs(now.minX - staged.minX) > limit || abs(now.minY - staged.minY) > limit ||
               abs(now.width - staged.width) > limit || abs(now.height - staged.height) > limit { removePaper() }
        }
        scheduleViewportReport()
    }

    @objc private func pdfViewChanged(_ note: Notification) {
        if let paperScale,
           (note.name == .PDFViewSelectionChanged && currentSelection != nil) || abs(scaleFactor - paperScale) > 0.001 {
            removePaper()
        }
        scheduleViewportReport()
    }

    private func scheduleViewportReport() {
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
            guard var target = viewport else { return }
            if case .fit = action {
                target.fitting = true
            } else {
                target.fitting = false
                target.scale = if case .zoomIn = action { target.scale * 1.25 } else { target.scale / 1.25 }
            }
            restore(target)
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
        // Continuous layout already knows the position of every page. A
        // preliminary go(to:) can reset the pan and enqueue a native jump.
        let position = convert(point, from: page)
        scrollClip(scroll, aligning: position, to: CGPoint(x: bounds.midX, y: bounds.midY))
    }

    private func scrollClip(_ scrollView: NSScrollView, aligning point: CGPoint, to anchor: CGPoint) {
        let clip = scrollView.contentView
        let from = clip.convert(point, from: self)
        let to = clip.convert(anchor, from: self)
        let proposed = CGRect(x: clip.bounds.minX + from.x - to.x, y: clip.bounds.minY + from.y - to.y,
                              width: clip.bounds.width, height: clip.bounds.height)
        let target = clip.constrainBoundsRect(proposed).origin
        guard abs(target.x - clip.bounds.minX) > 0.001 || abs(target.y - clip.bounds.minY) > 0.001 else { return }
        removePaper()
        clip.scroll(to: target)
        scrollView.reflectScrolledClipView(clip)
    }

    func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer, shouldAttemptToRecognizeWith event: NSEvent) -> Bool {
        pendingSourceClick = nil
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        guard event.type == .leftMouseDown, let source = sourceClickState?(),
              modifiers == .option || (modifiers.isEmpty && source.armed),
              sourceLocation(at: convert(event.locationInWindow, from: nil)) != nil else { return false }
        pendingSourceClick = (source.ticket, modifiers.isEmpty)
        return true
    }

    @objc private func didPickSource(_ sender: NSClickGestureRecognizer) {
        let click = pendingSourceClick
        pendingSourceClick = nil
        // A byte-identical handoff can advance the source map on this same view.
        guard let click, let source = sourceClickState?(), click.ticket == source.ticket,
              !click.requiresArmed || source.armed,
              let location = sourceLocation(at: sender.location(in: self)) else { return }
        clearSelection()
        clearMarker()
        onSourceClick?(location, source.ticket)
    }

    private func sourceLocation(at location: CGPoint) -> PreviewLocation? {
        guard visiblePaperRect.contains(location), let document, let page = page(for: location, nearest: false) else { return nil }
        let index = document.index(for: page)
        guard (0..<document.pageCount).contains(index), let number = UInt32(exactly: index + 1) else { return nil }
        let box = page.bounds(for: displayBox)
        let point = convert(location, to: page)
        guard box.contains(point) else { return nil }
        return PreviewLocation(page: number, x: point.x - box.minX, y: box.maxY - point.y)
    }

    private func pagePoint(for location: PreviewLocation) -> (PDFPage, CGPoint)? {
        guard let document, location.page > 0, Int(location.page) <= document.pageCount,
              location.x.isFinite, location.y.isFinite, let page = document.page(at: Int(location.page) - 1) else { return nil }
        let box = page.bounds(for: displayBox)
        return (page, CGPoint(x: box.minX + min(max(location.x, 0), box.width),
                              y: box.maxY - min(max(location.y, 0), box.height)))
    }

    func follow(_ location: PreviewLocation) {
        guard let (page, point) = pagePoint(for: location), let scroll = documentView?.enclosingScrollView else { return }
        let target = convert(point, from: page)
        let visible = visiblePaperRect
        guard !visible.contains(target) else { return }
        // Scroll only the axes that are out of view; a little context keeps the
        // next line readable. Do not recenter, zoom, clear selection, or flash.
        func shift(_ value: CGFloat, min low: CGFloat, max high: CGFloat) -> CGFloat {
            let padding = min(40, (high - low) / 4)
            if value < low { return value - low - padding }
            if value >= high { return value - high + padding }
            return 0
        }
        let displaced = CGPoint(x: visible.midX + shift(target.x, min: visible.minX, max: visible.maxX),
                                y: visible.midY + shift(target.y, min: visible.minY, max: visible.maxY))
        scrollClip(scroll, aligning: displaced, to: CGPoint(x: visible.midX, y: visible.midY))
        positionMarker()
        onViewportChange?()
    }

    func reveal(_ location: PreviewLocation) {
        guard let (page, point) = pagePoint(for: location) else { return }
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
