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
        print("PASS 48-page preview: latest-wins, ready pixels, no page reset, manual zoom/anchor, identical output, hidden mode, and session reset")
        print("MEASURE 48-page update: layout \(layoutTime), atomic swap \(install), handoff \(handoff), 5 ms main heartbeat max gap \(maxGap)")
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
