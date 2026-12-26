import AppKit
import PDFKit
import QuartzCore

@MainActor
extension WorkbenchVerification {
    /// Recreate the one-page notebook edit at 208%. The tool readout and the
    /// native PDFView frame can both be right even when the raster shrinks.
    static func checkNotebookPixelHandoff(_ model: WorkspaceModel, editor: NSTextView, in window: NSWindow) async throws {
        model.closeProject()
        model.openTemplate(.notesOrganizer)
        let title = "阅读：把摘录写成自己的话"
        let suffix = "ffasdsf"
        try await wait("notebook mounted before zoom", in: window) {
            editor.string.contains(title) && model.canExport && model.preview.displayedTicket == model.pdf?.id
        }
        let originalRange = (editor.string as NSString).range(of: title)
        try require(originalRange.location != NSNotFound, "Missing notebook source title")
        let initial = model.pdf?.id
        editor.insertText(title + " " + suffix, replacementRange: originalRange)
        try await wait("one-page notebook with the initial title", in: window) {
            model.pdf?.id != initial && model.canExport && model.preview.displayedTicket == model.pdf?.id
        }
        guard let surface = view(ofType: PreviewSurface.self, below: window.contentView),
              let before = surface.front, let page = before.document?.page(at: 0), let originalPage = page.pageRef,
              let scroll = before.documentView?.enclosingScrollView else {
            throw Failure(reason: "Missing native notebook PDF")
        }
        let sourceRange = (editor.string as NSString).range(of: suffix)
        let pdfRange = ((page.string ?? "") as NSString).range(of: suffix, options: .backwards)
        guard sourceRange.location != NSNotFound, pdfRange.location != NSNotFound,
              let heading = page.selection(for: pdfRange)?.bounds(for: page), !heading.isEmpty else {
            throw Failure(reason: "Missing the heading in source or on the rendered page")
        }
        editor.setSelectedRange(NSRange(location: NSMaxRange(sourceRange), length: 0))
        editor.scrollRangeToVisible(editor.selectedRange())

        // Use the underlying NSScrollView, which can zoom while PDFView still
        // advertises autoScales. Pan on both axes with the heading visible.
        scroll.setMagnification(2.08, centeredAt: .zero)
        let clip = scroll.contentView
        let point = before.convert(CGPoint(x: heading.midX - 24, y: heading.midY + 75), from: page)
        let target = clip.convert(point, from: before)
        let pan = CGRect(x: target.x - clip.bounds.width / 2, y: target.y - clip.bounds.height / 2,
                         width: clip.bounds.width, height: clip.bounds.height)
        clip.scroll(to: clip.constrainBoundsRect(pan).origin)
        scroll.reflectScrolledClipView(clip)
        NotificationCenter.default.post(name: NSScrollView.didLiveScrollNotification, object: scroll)
        try await wait("manual zoom reaches 208 percent", in: window) { model.preview.zoomPercent == 208 }

        let size = surface.bounds.size
        let paper = before.convert(page.bounds(for: .mediaBox), from: page)
        try require(model.preview.pageCount == 1 && paper.minX < -32 && paper.maxX > size.width + 32 &&
                    paper.minY < -32 && paper.maxY > size.height + 32 &&
                    before.visiblePaperRect.contains(before.convert(heading, from: page)),
                    "The single page is panned in both axes with the edited heading visible (\(paper), heading \(heading))")

        // Freeze the *old native* PDF-to-view mapping. Do not use the new
        // worker's Layout or getDrawingTransform to compute the pixel oracle.
        let origin = before.convert(CGPoint.zero, from: page)
        let x = before.convert(CGPoint(x: 1, y: 0), from: page)
        let y = before.convert(CGPoint(x: 0, y: 1), from: page)
        let mapping = CGAffineTransform(a: x.x - origin.x, b: x.y - origin.y,
                                        c: y.x - origin.x, d: y.y - origin.y, tx: origin.x, ty: origin.y)
        let oldPixels = try NotebookPixels(size: size, page: originalPage, mapping: mapping)

        let prior = model.pdf?.id
        try type("f", into: window)
        try require(editor.string.contains(suffix + "f"), "A native keystroke appends one character to the heading")
        try await wait("the updated notebook is presented", in: window) {
            model.pdf?.id != prior && model.canExport && model.preview.displayedTicket == model.pdf?.id
        }
        guard let after = surface.front, let updated = after.document?.page(at: 0), let updatedPage = updated.pageRef,
              updated.string?.contains(suffix + "f") == true, let composedLayer = surface.layer else {
            throw Failure(reason: "Missing the updated one-page notebook or its composited layer")
        }
        let expected = try NotebookPixels(size: size, page: updatedPage, mapping: mapping)
        func checkFrame() throws {
            let frame = after.convert(updated.bounds(for: .mediaBox), from: updated)
            try require(surface.front === after && model.preview.zoomPercent == 208 && model.preview.pageCount == 1 &&
                        window.firstResponder === editor && !window.isVisible &&
                        abs(frame.minX - paper.minX) <= 1 && abs(frame.maxX - paper.maxX) <= 1 &&
                        abs(frame.minY - paper.minY) <= 1 && abs(frame.maxY - paper.maxY) <= 1,
                        "The edit must keep the native page, both pan axes, and source focus (\(paper) → \(frame))")
            let actual = try NotebookPixels(size: size) { composedLayer.render(in: $0) }
            guard let referenceBand = expected.banner, let actualBand = actual.banner else {
                throw Failure(reason: "Notebook banner is missing from the reference or the composited preview at 208%")
            }
            try require(abs(actualBand.lowerBound - referenceBand.lowerBound) <= 3 &&
                        abs(actualBand.upperBound - referenceBand.upperBound) <= 3,
                        "The composited banner must be placed at the old zoom and pan: expected pixel rows \(referenceBand), got \(actualBand)")
            let update = actual.insertedInk(from: oldPixels, to: expected)
            try require(update.expected >= 30 && update.visible * 5 >= update.expected * 4,
                        "The new glyph must be visible at the old zoom and position, not just in the PDF model (\(update.visible)/\(update.expected) pixels)")
        }
        try checkFrame()
        // Repeat after the normal main-queue layout/notifications, without
        // taking a screen capture or ordering the window onto the desktop.
        await withCheckedContinuation { (next: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { next.resume() }
        }
        window.contentView?.layoutSubtreeIfNeeded()
        try checkFrame()
        print("PASS 208% single-page notebook: native edit, composited banner, and new glyph retain scale and both pan axes")
    }
}

/// Two samples per view point, top-down sRGB. Read the entire preview layer,
/// not the intermediate CGImage that may or may not be visible to the reader.
private struct NotebookPixels {
    let width: Int
    let height: Int
    private var rgba: [UInt8]

    init(size: CGSize, draw: (CGContext) -> Void) throws {
        width = Int(ceil(size.width * 2))
        height = Int(ceil(size.height * 2))
        rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drew = rgba.withUnsafeMutableBytes { raw -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                          bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
            draw(context)
            return true
        }
        guard drew else { throw WorkbenchVerification.Failure(reason: "Could not capture offscreen preview pixels") }
    }

    init(size: CGSize, page: CGPDFPage, mapping: CGAffineTransform) throws {
        try self.init(size: size) { context in
            context.concatenate(mapping)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(page.getBoxRect(.mediaBox))
            context.drawPDFPage(page)
        }
    }

    var banner: ClosedRange<Int>? {
        var first: Int?
        var last = 0
        for y in 0..<height {
            let row = y * width * 4
            var ink = 0
            for offset in stride(from: row, to: row + width * 4, by: 4) {
                if abs(Int(rgba[offset]) - 32) < 6 && abs(Int(rgba[offset + 1]) - 53) < 6 &&
                    abs(Int(rgba[offset + 2]) - 55) < 6 { ink += 1 }
            }
            if ink > width / 3 { first = first ?? y; last = y }
        }
        return first.map { $0...last }
    }

    func insertedInk(from before: Self, to after: Self) -> (visible: Int, expected: Int) {
        // Pick new ink that replaced solid paper, omitting antialiased edges.
        // A small neighborhood allows the native clip to snap by one point.
        let pad = 2
        var expected = 0
        var visible = 0
        for y in pad..<(height - pad) {
            for x in pad..<(width - pad) where after.isInk(x, y) && before.isPaper(x, y) {
                guard neighborhood(x, y, radius: pad, all: before.isPaper) else { continue }
                expected += 1
                if !neighborhood(x, y, radius: pad, all: { !isInk($0, $1) }) { visible += 1 }
            }
        }
        return (visible, expected)
    }

    private func neighborhood(_ x: Int, _ y: Int, radius: Int, all matches: (Int, Int) -> Bool) -> Bool {
        for row in (y - radius)...(y + radius) {
            for column in (x - radius)...(x + radius) where !matches(column, row) { return false }
        }
        return true
    }

    private func isInk(_ x: Int, _ y: Int) -> Bool {
        let i = (y * width + x) * 4
        return rgba[i] < 100 && rgba[i + 1] < 110 && rgba[i + 2] < 110 && rgba[i + 3] == 255
    }

    private func isPaper(_ x: Int, _ y: Int) -> Bool {
        let i = (y * width + x) * 4
        return rgba[i] > 230 && rgba[i + 1] > 230 && rgba[i + 2] > 230 && rgba[i + 3] == 255
    }
}
