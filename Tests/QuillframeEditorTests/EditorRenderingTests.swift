import AppKit
import SwiftUI
import Testing
@testable import QuillframeEditor

struct EditorRenderingTests {
    enum BackdropPlacement: CaseIterable {
        case ancestor, sibling
    }

    @Test(arguments: BackdropPlacement.allCases)
    @MainActor
    func glyphsRemainVisibleBesideTheGutter(backdropPlacement: BackdropPlacement) async throws {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 1024, height: 579)
        let window = NSWindow(contentRect: frame, styleMask: [.titled, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden

        let material = VibrantMaterial(frame: frame)
        material.material = .sidebar
        material.blendingMode = .behindWindow
        material.state = .active
        let root: NSView
        switch backdropPlacement {
        case .ancestor:
            root = material
        case .sibling:
            root = NSView(frame: frame)
            root.addSubview(material)
        }

        let source = "= A visible heading\n#let answer = 42\nPlain text should appear here.\n// Green comment\n"
        let editor = CodeEditor(documentID: UUID(), text: .constant(source))
            .frame(width: 365, height: 503)
            .clipped()
        let host = NSHostingView(rootView: editor)
        host.frame = root.bounds
        root.addSubview(host)
        window.contentView = root
        root.layoutSubtreeIfNeeded()
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        root.layoutSubtreeIfNeeded()

        let surface = try #require(editorSurface(in: root))
        #expect(surface.textView.string == source)
        // Snapshot the parent compositor, not the text view: its own bitmap may show
        // glyphs even when another view overdraws all of them in the visible pane.
        let sourceRect = NSRect(x: 4, y: 0, width: 165, height: 55)
        try #require(surface.textView.visibleRect.contains(sourceRect))
        let sourcePixels = try brightPixels(in: root.convert(sourceRect, from: surface.textView), of: root)
        #expect(sourcePixels > 80, "Expected visible source glyphs outside the gutter")

        let gutterRect = NSRect(x: 0, y: 0, width: surface.scrollView.frame.minX, height: 55)
        let gutterPixels = try brightPixels(in: root.convert(gutterRect, from: surface), of: root)
        #expect(gutterPixels > 8, "Line numbers should remain visible")
        #expect(!window.isVisible)
    }

    @MainActor
    private func editorSurface(in view: NSView) -> EditorSurface? {
        if let surface = view as? EditorSurface { return surface }
        for child in view.subviews {
            if let surface = editorSurface(in: child) { return surface }
        }
        return nil
    }

    @MainActor
    private func brightPixels(in rect: NSRect, of view: NSView) throws -> Int {
        let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
        view.cacheDisplay(in: rect, to: bitmap)
        var count = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.9,
                      min(color.redComponent, color.greenComponent, color.blueComponent) > 0.53 else { continue }
                count += 1
            }
        }
        return count
    }

    @MainActor
    private final class VibrantMaterial: NSVisualEffectView {
        override var allowsVibrancy: Bool { true }
    }
}
