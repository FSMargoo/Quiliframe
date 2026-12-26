import AppKit
import PDFKit
import QuillframeCore
import QuillframeEditor

extension WorkbenchVerification {
    static func checkSourceJump(_ model: WorkspaceModel, editor: NSTextView, in window: NSWindow) async throws {
        guard let chapter = model.activeDocument, chapter.name == "chapter.typ", !chapter.isDirty,
              model.documents.contains(where: { $0.name == "main.typ" }), let snapshot = model.pdf else {
            throw Failure(reason: "Missing saved multi-file fixture for PDF-to-source sync")
        }
        let first = EditorPosition(line: 2, column: 4)
        let second = EditorPosition(line: 2, column: 2)
        func location(_ position: EditorPosition) async throws -> PreviewLocation {
            let byteColumn = SourceCoordinates.utf8Column(fromScalar: position.column, line: position.line, in: chapter.text)
            guard let target = try await model.compiler.reveal(path: chapter.path.relativePath, line: position.line,
                                                               column: byteColumn, for: snapshot.id) else {
                throw Failure(reason: "Missing a rendered point on the included CJK line")
            }
            return target
        }
        let firstTarget = try await location(first)
        let secondTarget = try await location(second)
        model.closeTab(chapter.id)
        model.setLayout(.preview)
        try await wait("preview-only mode displays the current PDF with the included tab closed", in: window) {
            model.canPickSource && model.activeDocument?.name == "main.typ" && !model.documents.contains { $0.path == chapter.path }
        }
        model.preview.request(.fit)
        let plain = try SourceClickProbe(firstTarget, in: window)
        try require(!plain.accepts(), "An unarmed PDF click stays with PDFKit")
        model.toggleSourcePicking()
        try require(model.preview.isPickingSource, "Go to Source arms the displayed PDF")
        model.toggleSourcePicking()
        try require(!model.preview.isPickingSource, "A second Go to Source press cancels the pick")
        model.toggleSourcePicking()
        try require(!plain.accepts(modifiers: [.option, .shift]), "A modified PDF click does not trigger a source pick")
        try require(!plain.accepts(type: .rightMouseDown), "A secondary click does not trigger a source pick")
        try plain.click()
        try require(!model.preview.isPickingSource, "A PDF click consumes the one-shot pick")
        try await wait("PDF click opened the include and restored split view, caret and focus", in: window) {
            model.activeDocument?.path == chapter.path && model.layout == .split && model.selection == first && window.firstResponder === editor
        }
        let option = try SourceClickProbe(secondTarget, in: window)
        try option.click(modifiers: .option)
        try await wait("Option-click moved the native caret to a different position on the CJK line", in: window) {
            model.selection == second && window.firstResponder === editor
        }

        // An edit invalidates the source map even while the prior PDF is still on screen.
        model.toggleSourcePicking()
        try require(model.preview.isPickingSource, "Current PDF can be armed again")
        model.edit(chapter.text + "\n// Temporarily invalidate the preview.\n", in: model.activeDocumentID ?? chapter.id)
        try require(!model.preview.isPickingSource && !model.canPickSource && model.preview.displayedTicket == snapshot.id,
                    "A stale on-screen PDF cannot remain armed")
        model.toggleSourcePicking()
        try require(!model.preview.isPickingSource, "The toolbar cannot arm stale output")
        guard let edited = model.activeDocument else { throw Failure(reason: "Missing included document after PDF jump") }
        model.edit(chapter.text, in: edited.id)
        model.requestCompile()
        try await wait("restored fixture became current again", in: window) { model.canPickSource }
        print("PASS Go to Source is one-shot, reopens a closed include from preview-only, focuses the CJK caret, shares Option-click, and rejects stale output")
    }

    @MainActor
    private struct SourceClickProbe {
        let canvas: PreviewPDFView
        let recognizer: NSClickGestureRecognizer
        let point: CGPoint
        let window: NSWindow

        init(_ target: PreviewLocation, in window: NSWindow) throws {
            window.contentView?.layoutSubtreeIfNeeded()
            guard let canvas = view(ofType: PreviewSurface.self, below: window.contentView)?.front,
                  let page = canvas.document?.page(at: Int(target.page) - 1),
                  let recognizer = canvas.gestureRecognizers.compactMap({ $0 as? NSClickGestureRecognizer })
                    .first(where: { $0.target === canvas }) else { throw Failure(reason: "Missing PDF page or source recognizer") }
            let box = page.bounds(for: .mediaBox)
            let pagePoint = CGPoint(x: box.minX + target.x, y: box.maxY - target.y)
            let point = canvas.convert(pagePoint, from: page)
            try require(canvas.visiblePaperRect.contains(point), "The rendered CJK click target must be visible")
            self.canvas = canvas
            self.recognizer = recognizer
            self.point = point
            self.window = window
        }

        func accepts(type: NSEvent.EventType = .leftMouseDown, modifiers: NSEvent.ModifierFlags = []) -> Bool {
            guard let event = NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil),
                                                  modifierFlags: modifiers, timestamp: 0, windowNumber: window.windowNumber,
                                                  context: nil, eventNumber: 1, clickCount: 1, pressure: 1) else { return false }
            return canvas.gestureRecognizer(recognizer, shouldAttemptToRecognizeWith: event)
        }

        func click(modifiers: NSEvent.ModifierFlags = []) throws {
            try require(accepts(modifiers: modifiers), "The PDF delegates this click to source sync")
            // The window stays hidden; route the accepted event to the actual
            // target/action instead of posting desktop input.
            guard let action = recognizer.action else { throw Failure(reason: "Missing PDF source-click action") }
            try require(NSApp.sendAction(action, to: recognizer.target, from: LocatedClick(at: point)),
                        "The PDF's source-click target receives the action")
        }
    }

    private final class LocatedClick: NSClickGestureRecognizer {
        let point: CGPoint

        init(at point: CGPoint) {
            self.point = point
            super.init(target: nil, action: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func location(in view: NSView?) -> CGPoint { point }
    }
}
