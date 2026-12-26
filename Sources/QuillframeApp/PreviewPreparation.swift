import CoreGraphics
import Foundation
import PDFKit

/// Each job owns its PDF parser and bitmap context. Only immutable pixels or a
/// newly created, exclusively transferred PDFDocument cross to the view.
enum PreviewPreparation {
    private static let queue = DispatchQueue(label: "app.quillframe.preview", qos: .userInitiated)

    enum Document {
        case unchanged, invalid, parsed(PDFDocument)
    }

    struct Layout: Sendable {
        struct Paper: Sendable {
            let number: Int
            let frame: CGRect  // PDFView geometry, with a bottom-left origin.
        }

        let size: CGSize
        let backingScale: CGFloat
        let papers: [Paper]

        func matches(_ other: Self) -> Bool {
            guard size == other.size, backingScale == other.backingScale, papers.count == other.papers.count else { return false }
            let tolerance = 1 / max(1, backingScale)
            return zip(papers, other.papers).allSatisfy { lhs, rhs in
                lhs.number == rhs.number && abs(lhs.frame.minX - rhs.frame.minX) <= tolerance &&
                    abs(lhs.frame.minY - rhs.frame.minY) <= tolerance && abs(lhs.frame.maxX - rhs.frame.maxX) <= tolerance &&
                    abs(lhs.frame.maxY - rhs.frame.maxY) <= tolerance
            }
        }
    }

    static func document(from data: Data, replacing previous: Data?) async -> sending Document {
        await withCheckedContinuation { continuation in
            queue.async {
                let prepared: Document = autoreleasepool {
                    if data == previous { return .unchanged }
                    guard let document = PDFDocument(data: data), document.pageCount > 0 else { return .invalid }
                    return .parsed(document)
                }
                continuation.resume(returning: prepared)
            }
        }
    }

    static func paint(_ layout: Layout, from data: Data) async -> CGImage? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: autoreleasepool { render(layout, from: data) })
            }
        }
    }

    private static func render(_ layout: Layout, from data: Data) -> CGImage? {
        let size = layout.size
        guard size.width > 0, size.height > 0,
              let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider) else { return nil }
        // One bounded viewport, not a raster of every page or of a zoomed-out document.
        let scale = min(layout.backingScale, 3328 / max(size.width, size.height), sqrt(5_600_000 / (size.width * size.height)))
        let width = Int((size.width * scale).rounded(.up))
        let height = Int((size.height * scale).rounded(.up))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else { return nil }
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        context.setFillColor(red: 38 / 255, green: 38 / 255, blue: 38 / 255, alpha: 1)
        context.fill(CGRect(origin: .zero, size: size))
        for paper in layout.papers {
            guard let page = pdf.page(at: paper.number), !paper.frame.isEmpty else { return nil }
            guard drawPaper(page, in: paper.frame, context: context) else { return nil }
        }
        return context.makeImage()
    }

    static func paperSize(_ page: CGPDFPage) -> CGSize {
        let box = page.getBoxRect(.mediaBox)
        return page.rotationAngle % 180 == 0 ? box.size : CGSize(width: box.height, height: box.width)
    }

    /// Both the preview and slide projector render into bottom-left-origin contexts.
    @discardableResult
    static func drawPaper(_ page: CGPDFPage, in frame: CGRect, context: CGContext) -> Bool {
        let size = paperSize(page)
        guard size.width > 0, size.height > 0, !frame.isEmpty else { return false }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: frame)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(frame)
        // getDrawingTransform shrinks but never enlarges. Normalize first,
        // including rotation and box origin, then scale to the displayed paper.
        context.translateBy(x: frame.minX, y: frame.minY)
        context.scaleBy(x: frame.width / size.width, y: frame.height / size.height)
        context.concatenate(page.getDrawingTransform(.mediaBox, rect: CGRect(origin: .zero, size: size),
                                                     rotate: 0, preserveAspectRatio: false))
        context.drawPDFPage(page)
        return true
    }
}
