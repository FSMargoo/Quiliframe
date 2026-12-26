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
    private let input: EditorInputSettings
    private let inputActive: Bool
    private let diagnostics: [EditorDiagnostic]
    private let focusRequest: UUID?
    private let completionProvider: EditorCompletionProvider?
    private let onSelection: (EditorPosition) -> Void
    private let selectionContext: (() -> UInt64)?
    private let onContextualSelection: ((EditorPosition, UInt64) -> Void)?

    /// Pass a fresh `focusRequest` to move keyboard focus to the editor when it is visible and its
    /// window is key. Ordinary updates, including initial creation, don't take focus from other controls.
    /// `onContextualSelection` receives the `selectionContext` value captured when the editor
    /// observed the change, before its deferred delivery to SwiftUI.
    public init(
        documentID: UUID,
        text: Binding<String>,
        jump: EditorJump? = nil,
        fontSize: CGFloat = 10,
        wrapsLines: Bool = true,
        fontName: String? = nil,
        input: EditorInputSettings = .init(),
        inputActive: Bool = true,
        diagnostics: [EditorDiagnostic] = [],
        focusRequest: UUID? = nil,
        completionProvider: EditorCompletionProvider? = nil,
        selectionContext: (() -> UInt64)? = nil,
        onContextualSelection: ((EditorPosition, UInt64) -> Void)? = nil,
        onSelection: @escaping (EditorPosition) -> Void = { _ in }
    ) {
        self.documentID = documentID
        self._text = text
        self.jump = jump
        self.fontSize = fontSize
        self.wrapsLines = wrapsLines
        self.fontName = fontName
        self.input = input
        self.inputActive = inputActive
        self.diagnostics = diagnostics
        self.focusRequest = focusRequest
        self.completionProvider = completionProvider
        self.selectionContext = selectionContext
        self.onContextualSelection = onContextualSelection
        self.onSelection = onSelection
    }

    public func makeNSView(context: Context) -> NSView {
        EditorSurface()
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        guard let surface = nsView as? EditorSurface else { return }
        let provider: EditorCompletionProvider? = completionProvider
        surface.completions.provider = provider
        surface.selectionContext = selectionContext
        surface.input.enabled = inputActive
        surface.input.settings = input
        surface.update(documentID: documentID, source: text, jump: jump, fontSize: fontSize,
                       wrapsLines: wrapsLines, fontName: fontName, diagnostics: diagnostics, focusRequest: focusRequest)
        let binding = $text
        surface.onEdit = { binding.wrappedValue = $0 }
        let onSelection = self.onSelection
        let onContextualSelection = self.onContextualSelection
        surface.onSelection = { position, context in
            onSelection(position)
            if let context { onContextualSelection?(position, context) }
        }
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        guard let surface = nsView as? EditorSurface else { return }
        surface.onEdit = nil
        surface.selectionContext = nil
        surface.onSelection = nil
        surface.input.endSession()
        surface.cancelPendingFocus()
        surface.completions.dismiss()
        surface.completions.provider = nil
    }
}
