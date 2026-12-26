import AppKit
import PDFKit
import QuillframeCore

/// No window is shown. A gated worker makes the handoff and stale-result tests
/// deterministic without adding sleeps to the production preview.
@MainActor
extension WorkbenchVerification {
    static func checkPreviewPipeline() async throws {
        let engine = CompilerService()
        let base = """
        #set page(width: 300pt, height: 458pt, margin: 0pt, fill: rgb("#203245"))
        #set text(fill: white)
        #rect(width: 100%, height: 128pt, fill: rgb("#e35d2c"))
        """
        let pages = (1...48).map { index in
            "\nPart \(index) — $sum_(i=0)^n i$\n" + (index == 48 ? "" : "#pagebreak()\n")
        }.joined()
        let a = try await compilePreview(base + pages + "Alpha", using: engine)
        let b = try await compilePreview(base + pages + "Beta", using: engine)
        let c = try await compilePreview(base + pages + "Gamma", using: engine)
        let onePage = try await compilePreview(base + "\nOne page", using: engine)
        try require(a.pageCount == 48 && c.pageCount == 48 && onePage.pageCount == 1, "Expected 48-page and one-page preview fixtures")

        let gate = PaintGate()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 448, height: 560), styleMask: [.titled], backing: .buffered, defer: false)
        let surface = PreviewSurface(frame: NSRect(x: 0, y: 0, width: 448, height: 560), paint: gate.paint)
        let commands = PreviewCommands()
        window.contentView = surface
        func show(_ snapshot: PDFSnapshot?, active: Bool = true) {
            surface.update(snapshot, active: active, commands: commands) { _, _ in }
        }
        show(a)
        do {
            try await wait("48-page document painted", in: window) { surface.displayedTicket == a.id }
        } catch {
            throw Failure(reason: "\(error.localizedDescription); surface \(surface.bounds), layout \(String(describing: gate.lastLayout)), rasterized \(gate.hasPixels)")
        }
        guard let original = surface.front,
              let image = original.preparedPaper?.image,
              let frame = gate.lastLayout?.papers.first(where: { $0.number == 1 })?.frame else {
            throw Failure(reason: "Ready pixels not found; paper \(surface.front?.preparedPaper != nil), staged \(String(describing: gate.lastLayout)), live \(String(describing: surface.front?.paperLayout(backingScale: 1)))")
        }
        // Verify the band's color/order in the actual composited paper layer.
        let visible = surface.bounds.intersection(frame)
        let scan = try stride(from: visible.maxY - 12, to: visible.minY + 10, by: -18).map { y in
            try sample(image, in: surface.bounds, at: CGPoint(x: visible.midX, y: y))
        }
        let orange = scan.firstIndex(where: { $0.0 > $0.2 + 60 })
        let blue = scan.lastIndex(where: { $0.2 > $0.0 + 18 })
        try require(orange != nil && blue != nil && orange! < blue!,
                    "The ready paper has the intended color and orientation (\(frame); \(scan))")

        commands.request(.page(2))
        commands.request(.zoomIn)
        guard let viewport = original.viewport, let center = viewport.center else { throw Failure(reason: "Missing page-two viewport") }
        try require(viewport.page == 2 && !viewport.fitting, "Regression starts on page two at a manual zoom")
        gate.holdNext()
        show(b)
        try await wait("new pixels held in the worker", in: window) { gate.isHeld }
        try require(surface.front === original && surface.displayedTicket == a.id && commands.currentPage == 2,
                    "Preparing the next PDF does not touch the live view or publish a reset page count")
        show(c)
        gate.release()
        let started = ContinuousClock.now
        var heartbeat = started
        var maxGap: Duration = .zero
        while surface.displayedTicket != c.id && ContinuousClock.now - started < .seconds(4) {
            try require(surface.displayedTicket == a.id && surface.front === original && commands.currentPage == 2,
                        "A stale render must not take over or briefly jump to page one")
            try await Task.sleep(for: .milliseconds(5))
            let now = ContinuousClock.now
            maxGap = max(maxGap, now - heartbeat)
            heartbeat = now
        }
        guard let latest = surface.front, let position = latest.viewport, let restored = position.center else {
            throw Failure(reason: "No committed PDF viewport")
        }
        try require(surface.displayedTicket == c.id && latest !== original && latest.preparedPaper != nil && commands.currentPage == 2,
                    "Only the latest view takes over, with pixels already attached")
        try require(original.document == nil && original.preparedPaper == nil && original.superview == nil,
                    "The retired PDF and its raster are detached even if AppKit still holds the view")
        try require(!position.fitting && abs(viewport.scale - position.scale) < 0.001 &&
                    abs(center.x - restored.x) < 0.008 && abs(center.y - restored.y) < 0.008,
                    "Zoom and in-page anchor persist (\(center) → \(restored))")
        let layoutTime = surface.lastLayoutTime
        let install = surface.lastInstallTime
        let handoff = ContinuousClock.now - started

        let identical = PDFSnapshot(id: UUID(), revision: 2, data: c.data, pageCount: c.pageCount)
        show(identical)
        try await wait("identical output advanced source sync ticket", in: window) { surface.displayedTicket == identical.id }
        try require(surface.front === latest, "Byte-identical output does not reload the visible PDFKit view")

        show(onePage, active: false)
        try require(surface.front === latest, "Editor-only mode skips preview preparation")
        show(onePage)
        try await wait("shorter document presented", in: window) { surface.displayedTicket == onePage.id }
        try require(commands.currentPage == 1 && commands.pageCount == 1 && abs((surface.front?.scaleFactor ?? 0) - viewport.scale) < 0.001,
                    "A shorter result clamps the page and retains explicit zoom")
        gate.holdNext()
        show(b)
        try await wait("old-session result entered staging", in: window) { gate.isHeld }
        commands.reset()
        try require(surface.front == nil && commands.currentPage == 0, "Changing projects clears the prior project's paper")
        show(c)
        gate.release()
        try await wait("new session won over the in-flight render", in: window) { surface.displayedTicket == c.id }
        try require(commands.currentPage == 1, "A prior project's viewport must not carry over")
        try await checkManualViewportHandoff(surface, commands: commands, window: window, gate: gate, next: b)
        print("PASS 48-page preview: latest-wins, ready pixels, no page reset, manual zoom/anchor, identical output, hidden mode, and session reset")
        print("MEASURE 48-page update: layout \(layoutTime), atomic swap \(install), handoff \(handoff), 5 ms main heartbeat max gap \(maxGap)")
    }

    private static func checkManualViewportHandoff(_ surface: PreviewSurface, commands: PreviewCommands,
                                                   window: NSWindow, gate: PaintGate, next: PDFSnapshot) async throws {
        guard let original = surface.front, let scroll = original.documentView?.enclosingScrollView,
              let second = original.document?.page(at: 1), let third = original.document?.page(at: 2) else {
            throw Failure(reason: "Missing native clip and page gap")
        }
        // The inner PDFKit scroll view can set a manual scale while the outer
        // PDFView still says autoScales. Exercise that state independently of +.
        commands.request(.fit)
        scroll.setMagnification(2.75, centeredAt: .zero)

        func panToGap(in view: PreviewPDFView) throws {
            let top = view.convert(second.bounds(for: .mediaBox), from: second).minY
            let bottom = view.convert(third.bounds(for: .mediaBox), from: third).maxY
            try require(top - bottom > 2, "The test needs a real gap between pages (\(top) vs \(bottom))")
            let clip = scroll.contentView
            let x = view.convert(CGPoint(x: 179, y: 0), from: second).x
            let anchor = clip.convert(CGPoint(x: x, y: bottom + (top - bottom) * 0.35), from: view)
            let bounds = clip.bounds
            let proposed = CGRect(x: anchor.x - bounds.width / 2, y: anchor.y - bounds.height / 2,
                                  width: bounds.width, height: bounds.height)
            clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
            scroll.reflectScrolledClipView(clip)
        }

        gate.holdNext()
        surface.update(next, active: true, commands: commands) { _, _ in }
        try await wait("new PDF waits for pixels before swapping", in: window) { gate.isHeld }
        defer { gate.release() }
        scroll.setMagnification(2.4, centeredAt: .zero)
        try panToGap(in: original)
        let center = CGPoint(x: original.visiblePaperRect.midX, y: original.visiblePaperRect.midY)
        let scale = original.scaleFactor
        let before = [second, third].map { original.convert($0.bounds(for: .mediaBox), from: $0) }
        let originalAnchor = original.viewport
        let originalClip = scroll.contentView.bounds
        func roundTrip(_ view: PreviewPDFView, _ point: CGPoint, _ page: PDFPage) -> String {
            let paper = view.convert(point, to: page)
            return "\(point) → \(paper) → \(view.convert(paper, from: page))"
        }
        let originalPoints = [second, third].map { roundTrip(original, center, $0) }
        try require(original.autoScales && abs(scale - 2.4) < 0.001 &&
                    before[1].maxY < center.y && center.y < before[0].minY &&
                    abs(original.convert(center, to: second).x - 179) < 1,
                    "Native zoom and horizontal pan with the clip midpoint in the gap: automatic \(original.autoScales), scale \(scale), center \(center), pages \(before)")
        gate.release()
        try await wait("the latest manual pan and native zoom reach the replacement", in: window) {
            surface.displayedTicket == next.id
        }
        guard let replacement = surface.front, let document = replacement.document,
              let newSecond = document.page(at: 1), let newThird = document.page(at: 2) else {
            throw Failure(reason: "Missing replaced PDF and page gap")
        }
        // Let PDFKit deliver any deferred layout or scrolling from the swap.
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
        window.contentView?.layoutSubtreeIfNeeded()
        let after = [newSecond, newThird].map { replacement.convert($0.bounds(for: .mediaBox), from: $0) }
        try require(abs(scale - replacement.scaleFactor) < 0.001 && zip(before, after).allSatisfy {
            abs($0.minX - $1.minX) <= 1 && abs($0.minY - $1.minY) <= 1
        }, "Gap and both axes stay within one view point: \(before) → \(after), scale \(scale) → \(replacement.scaleFactor), anchor \(String(describing: originalAnchor)) → \(String(describing: replacement.viewport)), clip \(originalClip) → \(String(describing: replacement.documentView?.enclosingScrollView?.contentView.bounds)), round trips \(originalPoints)")
        try require(replacement.preparedPaper != nil, "The replacement already has correctly positioned pixels")

        // Auto-follow within the same viewport must neither pan nor discard the
        // ready pixels; a later explicit sync still works separately.
        let point = CGPoint(x: replacement.visiblePaperRect.midX, y: replacement.visiblePaperRect.maxY - 80)
        let glyph = replacement.convert(point, to: newSecond)
        let bounds = newSecond.bounds(for: .mediaBox)
        try require(bounds.contains(glyph), "The follow target is independently inside the visible second page")
        commands.requestReveal(.init(page: 2, x: glyph.x - bounds.minX, y: bounds.maxY - glyph.y),
                               for: next.id, followsEditor: true)
        try require(replacement.convert(bounds, from: newSecond) == after[0] && replacement.preparedPaper != nil,
                    "A target already in view does not move the PDF or invalidate its pixels")
        print("PASS Native magnification and last-minute horizontal/vertical pan round-trip across an inter-page gap; visible caret does not move the PDF")
    }

    private static func compilePreview(_ source: String, using compiler: CompilerService) async throws -> PDFSnapshot {
        let result = try await compiler.compile(.init(root: nil, entry: "paper.typ", overlays: ["paper.typ": source]), ticket: UUID())
        guard let bytes = result.pdf else { throw Failure(reason: "Preview fixture did not compile: \(result.diagnostics)") }
        return PDFSnapshot(id: result.ticket, revision: 1, data: bytes, pageCount: result.pageCount)
    }

    private static func sample(_ image: CGImage, in view: CGRect, at point: CGPoint) throws -> (Int, Int, Int) {
        let x = Int((point.x / view.width) * CGFloat(image.width))
        let y = Int((1 - point.y / view.height) * CGFloat(image.height))
        guard let pixel = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            throw Failure(reason: "Expected a sample inside the viewport")
        }
        var rgb = [UInt8](repeating: 0, count: 4)
        let drawn = rgb.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(data: raw.baseAddress, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        try require(drawn, "Read a pixel from the prepared paper")
        return (Int(rgb[0]), Int(rgb[1]), Int(rgb[2]))
    }

    private final class PaintGate {
        private var shouldHold = false
        private var continuation: CheckedContinuation<Void, Never>?
        var isHeld: Bool { continuation != nil }
        private(set) var lastLayout: PreviewPreparation.Layout?
        private(set) var hasPixels = false

        func holdNext() { shouldHold = true }

        func release() {
            let ready = continuation
            continuation = nil
            ready?.resume()
        }

        func paint(_ layout: PreviewPreparation.Layout, _ data: Data) async -> CGImage? {
            if shouldHold {
                shouldHold = false
                await withCheckedContinuation { continuation = $0 }
            }
            lastLayout = layout
            let image = await PreviewPreparation.paint(layout, from: data)
            hasPixels = image != nil
            return image
        }
    }
}
