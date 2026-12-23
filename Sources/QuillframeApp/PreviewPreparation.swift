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
        guard size.width > 0, size.height > 0, !layout.papers.isEmpty,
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
            context.saveGState()
            context.clip(to: paper.frame)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(paper.frame)
            context.concatenate(page.getDrawingTransform(.mediaBox, rect: paper.frame, rotate: 0, preserveAspectRatio: false))
            context.drawPDFPage(page)
            context.restoreGState()
        }
        return context.makeImage()
    }
}
