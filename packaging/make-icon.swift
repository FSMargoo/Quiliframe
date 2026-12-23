import AppKit
import CoreGraphics
import Foundation

private func color(_ rgb: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(rgb >> 16 & 255) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: alpha)
}

private func rounded(_ rect: CGRect, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil)
}

private struct LineArt {
    let context: CGContext
    let width: CGFloat

    func stroke(_ path: CGPath, width: CGFloat? = nil, opacity: CGFloat = 1) {
        context.addPath(path)
        context.setLineWidth(width ?? self.width)
        context.setStrokeColor(color(0xececed, alpha: opacity))
        context.strokePath()
    }

    func lines(_ points: [(CGFloat, CGFloat)], width: CGFloat? = nil, opacity: CGFloat = 1) {
        guard let first = points.first else { return }
        let path = CGMutablePath()
        path.move(to: CGPoint(x: first.0, y: first.1))
        for (x, y) in points.dropFirst() { path.addLine(to: CGPoint(x: x, y: y)) }
        stroke(path, width: width, opacity: opacity)
    }

    func keys(_ centers: [CGFloat], y: CGFloat, size: CGSize) {
        context.setFillColor(color(0xececed))
        for x in centers {
            context.fillEllipse(in: CGRect(x: x - size.width / 2, y: y - size.height / 2,
                                           width: size.width, height: size.height))
        }
    }

    func keys(_ count: Int, centeredAt x: CGFloat, y: CGFloat, spacing: CGFloat, size: CGSize) {
        let start = x - spacing * CGFloat(count - 1) / 2
        keys((0..<count).map { start + spacing * CGFloat($0) }, y: y, size: size)
    }
}

private func drawTypewriter(in context: CGContext, pixels: Int) {
    context.setLineCap(.round)
    context.setLineJoin(.round)

    if pixels == 16 {
        // Use pixel coordinates for the smallest representation to preserve the open counters.
        context.saveGState()
        defer { context.restoreGState() }
        context.scaleBy(x: 150.0 / 16, y: 150.0 / 16)
        let ink = LineArt(context: context, width: 0.78)
        ink.lines([(6.58, 4.45), (6.58, 3.48), (10.51, 3.48), (10.51, 8.54)], width: 0.69, opacity: 0.77)
        ink.lines([(5.55, 8.54), (5.55, 4.49), (8.54, 4.49), (9.52, 5.47), (9.52, 8.54)])
        ink.lines([(8.54, 4.49), (8.54, 5.47), (9.52, 5.47)], width: 0.58)
        ink.lines([(6.66, 5.91), (7.96, 5.91)], width: 0.49, opacity: 0.83)
        ink.lines([(6.66, 6.78), (8.42, 6.78)], width: 0.49, opacity: 0.83)
        ink.lines([(6.66, 7.65), (7.74, 7.65)], width: 0.49, opacity: 0.83)

        ink.lines([(4.68, 8.62), (11.32, 8.62)], width: 0.91)
        ink.lines([(4.75, 8.76), (3.73, 10.73), (3.73, 11.77), (4.32, 12.25),
                   (11.68, 12.25), (12.27, 11.77), (12.27, 10.73), (11.25, 8.76)])
        ink.keys([5.5, 7.24, 8.76, 10.5], y: 9.53, size: CGSize(width: 0.74, height: 0.68))
        ink.keys([6.5, 8, 9.5], y: 10.55, size: CGSize(width: 0.74, height: 0.68))
        ink.lines([(6.55, 11.49), (9.45, 11.49)], width: 0.56)
        return
    }

    let compact = pixels == 32
    let ink = LineArt(context: context, width: compact ? 3.85 : pixels == 64 ? 2.85 : 2.45)
    ink.lines([(61, 41), (61, 34), (97, 34), (97, 75)], width: ink.width * 0.85, opacity: 0.76)
    ink.lines([(53, 75), (53, 41), (82, 41), (91, 50), (91, 75)])
    ink.lines([(82, 41), (82, 50), (91, 50)], width: ink.width * 0.82)
    for (y, end) in [(56.0, 84.0), (62.5, 84.0), (69.0, 76.0)] as [(CGFloat, CGFloat)] {
        ink.lines([(60, y), (end, y)], width: ink.width * 0.68, opacity: 0.79)
    }

    ink.stroke(rounded(CGRect(x: 42, y: 75, width: 66, height: 7), radius: 3))
    let chassis = CGMutablePath()
    chassis.move(to: CGPoint(x: 43, y: 81))
    chassis.addLine(to: CGPoint(x: 35.5, y: 99))
    chassis.addQuadCurve(to: CGPoint(x: 35, y: 102), control: CGPoint(x: 35, y: 100.5))
    chassis.addLine(to: CGPoint(x: 35, y: 109))
    chassis.addQuadCurve(to: CGPoint(x: 40, y: 114), control: CGPoint(x: 35, y: 114))
    chassis.addLine(to: CGPoint(x: 110, y: 114))
    chassis.addQuadCurve(to: CGPoint(x: 115, y: 109), control: CGPoint(x: 115, y: 114))
    chassis.addLine(to: CGPoint(x: 115, y: 102))
    chassis.addQuadCurve(to: CGPoint(x: 114.5, y: 99), control: CGPoint(x: 115, y: 100.5))
    chassis.addLine(to: CGPoint(x: 107, y: 81))
    ink.stroke(chassis)
    ink.lines([(35, 101.5), (115, 101.5)], width: ink.width * 0.68, opacity: 0.78)

    if compact {
        // Fit each dot into its own pixel to keep the two rows distinct.
        let unit = 150.0 / 32
        let key = CGSize(width: 0.93 * unit, height: 0.83 * unit)
        ink.keys([10.5, 12.5, 14.5, 17.5, 19.5, 21.5].map { $0 * unit }, y: 18.5 * unit, size: key)
        ink.keys([11.5, 14.5, 17.5, 20.5].map { $0 * unit }, y: 20.5 * unit, size: key)
        ink.lines([(13.5 * unit, 22.6 * unit), (18.5 * unit, 22.6 * unit)], width: 3.7)
    } else {
        ink.keys(7, centeredAt: 75, y: 88.6, spacing: 7.6, size: CGSize(width: 3.8, height: 3.25))
        ink.keys(6, centeredAt: 75, y: 95.3, spacing: 7.9, size: CGSize(width: 4, height: 3.4))
        ink.lines([(65, 108), (85, 108)], width: 2.75)
    }
}

private func drawIcon(pixels: Int) throws -> Data {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        throw CocoaError(.fileWriteUnknown)
    }
    let scale = CGFloat(pixels) / 150
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)

    let tileBounds = CGRect(x: 13, y: 12, width: 124, height: 124)
    let radius: CGFloat = 27
    let tile = rounded(tileBounds, radius: radius)
    context.saveGState()
    // Quartz measures shadow parameters in the bitmap's default coordinate space.
    context.setShadow(offset: CGSize(width: 0, height: -2.8 * scale), blur: 3.8 * scale,
                      color: color(0x000000, alpha: 0.52))
    context.setFillColor(color(0x222326))
    context.addPath(tile)
    context.fillPath()
    context.restoreGState()

    func gradient(_ colors: [UInt32], _ locations: [CGFloat]) {
        guard let paint = CGGradient(colorsSpace: space, colors: colors.map { color($0) } as CFArray,
                                     locations: locations) else { return }
        context.drawLinearGradient(paint, start: CGPoint(x: 24, y: 12), end: CGPoint(x: 108, y: 134),
                                   options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    }

    context.saveGState()
    context.addPath(tile)
    context.clip()
    gradient([0x4b4e55, 0x3b3d42, 0x2b2c2f, 0x232426, 0x1d1e20], [0, 0.22, 0.54, 0.85, 1])
    context.restoreGState()

    context.saveGState()
    let rimWidth: CGFloat = pixels <= 32 ? 1.4 : 0.95
    let inset = rimWidth / 2
    context.addPath(rounded(tileBounds.insetBy(dx: inset, dy: inset), radius: radius - inset))
    context.setLineWidth(rimWidth)
    context.replacePathWithStrokedPath()
    context.clip()
    gradient([0xc3c6cc, 0x93969d, 0x66686d, 0x4d4e52], [0, 0.27, 0.62, 1])
    context.restoreGState()

    drawTypewriter(in: context, pixels: pixels)
    guard let image = context.makeImage(),
          let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
        throw CocoaError(.fileWriteUnknown)
    }
    return png
}

guard CommandLine.arguments.count == 2 else { throw CocoaError(.fileWriteInvalidFileName) }
let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try drawIcon(pixels: size).write(to: destination.appendingPathComponent("icon_\(size)x\(size).png"))
    try drawIcon(pixels: size * 2).write(to: destination.appendingPathComponent("icon_\(size)x\(size)@2x.png"))
}
