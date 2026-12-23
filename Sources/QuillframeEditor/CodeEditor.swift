import AppKit
import SwiftUI

/// An AppKit source editor. Keep this view's SwiftUI identity stable across document IDs to retain
/// each document's undo history and viewport. All public positions use Unicode scalar columns.
@MainActor
public struct CodeEditor: NSViewRepresentable {
    private let documentID: UUID
    @Binding private var text: String
    private let jump: EditorJump?
    private let fontSize: CGFloat
    private let wrapsLines: Bool
    private let fontName: String?
    private let diagnostics: [EditorDiagnostic]
    private let focusRequest: UUID?
    private let completionProvider: EditorCompletionProvider?
    private let onSelection: (EditorPosition) -> Void

    /// Pass a fresh `focusRequest` to move keyboard focus to the editor when it is visible and its
    /// window is key. Ordinary updates, including initial creation, don't take focus from other controls.
    public init(
        documentID: UUID,
        text: Binding<String>,
        jump: EditorJump? = nil,
        fontSize: CGFloat = 10,
        wrapsLines: Bool = true,
        fontName: String? = nil,
        diagnostics: [EditorDiagnostic] = [],
        focusRequest: UUID? = nil,
        completionProvider: EditorCompletionProvider? = nil,
        onSelection: @escaping (EditorPosition) -> Void = { _ in }
    ) {
        self.documentID = documentID
        self._text = text
        self.jump = jump
        self.fontSize = fontSize
        self.wrapsLines = wrapsLines
        self.fontName = fontName
        self.diagnostics = diagnostics
        self.focusRequest = focusRequest
        self.completionProvider = completionProvider
        self.onSelection = onSelection
    }

    public func makeNSView(context: Context) -> NSView {
        EditorSurface()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let surface = nsView as? EditorSurface else { return }
        let provider: EditorCompletionProvider? = completionProvider
        surface.completions.provider = provider
        surface.update(documentID: documentID, source: text, jump: jump, fontSize: fontSize,
                       wrapsLines: wrapsLines, fontName: fontName, diagnostics: diagnostics, focusRequest: focusRequest)
        let binding = $text
        surface.onEdit = { binding.wrappedValue = $0 }
        surface.onSelection = onSelection
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        guard let surface = nsView as? EditorSurface else { return }
        surface.onEdit = nil
        surface.onSelection = nil
        surface.cancelPendingFocus()
        surface.completions.dismiss()
        surface.completions.provider = nil
    }
}
