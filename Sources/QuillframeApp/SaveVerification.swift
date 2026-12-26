import AppKit
import PDFKit
import QuillframeWorkspace

@MainActor
extension WorkbenchVerification {
    static func checkSaveAndReplace(_ model: WorkspaceModel, in window: NSWindow, directory: URL) async throws {
        let folder = directory.appendingPathComponent("Save and Replace", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let url = folder.appendingPathComponent("线性代数 试稿.typ")
        let draft = "Draft replacement marker.\n"
        try Data("Previous disk version.\n".utf8).write(to: url)
        model.closeProject() // Only the offscreen fixture is replaced.
        model.openTemplate(.blank)
        guard let id = model.activeDocumentID else { throw Failure(reason: "Missing draft to save") }
        model.edit(draft, in: id)
        func shows(_ text: String) -> Bool {
            model.canExport && model.preview.displayedTicket == model.pdf?.id &&
                (view(ofType: PreviewSurface.self, below: window.contentView)?.front?.document?.page(at: 0)?.string ?? "").contains(text)
        }
        try await wait("unsaved draft preview", in: window) { shows("Draft replacement marker") }
        let firstTicket = model.pdf?.id
        // Same path that the save panel takes after its Replace confirmation.
        try model.saveDocument(id, to: url, keepEditing: true)
        try require(try Data(contentsOf: url) == Data(draft.utf8), "First save replaces the selected fixture")
        try require(model.activeDocumentID == id && model.activeDocument?.snapshot != nil && !model.hasUnsavedChanges &&
                    model.entry?.name == model.activeDocument?.name, "First save rebinds the same editor and typesetting entry")
        try await wait("saved draft compiled in its project folder", in: window) {
            shows("Draft replacement marker") && model.pdf?.id != firstTicket
        }
        guard let editor = view(ofType: NSTextView.self, below: window.contentView,
                                matching: { $0.accessibilityLabel() == "Typst source editor" }) else {
            throw Failure(reason: "No native editor after saving")
        }
        try await wait("focus returned after first save", in: window) { window.firstResponder === editor }
        editor.setSelectedRange(NSRange(location: 0, length: 0))
        try type("A", into: window)
        try await wait("native edit after Replace reaches the PDF", in: window) { shows("ADraft replacement marker") }

        let saved = model.activeDocument?.text ?? ""
        // Give the already-open original a different revision, then explicitly
        // replace it from the buffer. The next ordinary save must not conflict.
        try Data("External version.\n".utf8).write(to: url, options: .atomic)
        try model.saveDocument(id, to: url, keepEditing: false)
        try require(!model.hasUnsavedChanges && model.activeDocument?.snapshot?.text == saved &&
                    (try Data(contentsOf: url)) == Data(saved.utf8), "Replace original updates the open tab's save baseline")
        let error = "#quillframe_save_error()\n"
        editor.insertText(error, replacementRange: NSRange(location: (editor.string as NSString).length, length: 0))
        try await wait("live diagnostic after replacing an open file", in: window) {
            model.typesetStatus == .failed && model.diagnostics.contains { $0.path == model.entry?.relativePath } &&
                (model.activeDocument.map { !model.editorDiagnostics(for: $0).isEmpty } ?? false)
        }
        editor.insertText("Live save recovery.\n", replacementRange: (editor.string as NSString).range(of: error))
        try await wait("PDF recovers from the live diagnostic", in: window) { shows("Live save recovery.") && model.issueCount == 0 }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: url.path)
        var savedNormally = false
        model.saveDocument(id) { savedNormally = $0 }
        try await wait("ordinary save after Replace", in: window) { savedNormally }
        try require(savedNormally && !model.hasUnsavedChanges && (try Data(contentsOf: url)) == Data(editor.string.utf8),
                    "Ordinary save works after Replace and metadata drift")

        // File → Refresh Project now reconciles a clean editor with a disk replacement.
        try Data("#quillframe_external_error()\n".utf8).write(to: url, options: .atomic)
        model.refreshProject()
        try await wait("refresh recompiles a replaced clean file and its error", in: window) {
            model.typesetStatus == .failed && model.issueCount > 0 && editor.string.contains("quillframe_external_error")
        }
        model.edit("Protected unsaved edit.\n", in: id)
        try Data("Different disk text.\n".utf8).write(to: url, options: .atomic)
        try await wait("pre-refresh dirty buffer compiled", in: window) { shows("Protected unsaved edit.") }
        let dirtyTicket = model.pdf?.id
        model.refreshProject()
        try await wait("refresh preserves unsaved text and compiles it", in: window) {
            shows("Protected unsaved edit.") && model.pdf?.id != dirtyTicket
        }
        try require(model.hasUnsavedChanges && (try Data(contentsOf: url)) == Data("Different disk text.\n".utf8),
                    "Refresh neither reloads a dirty tab nor overwrites disk")
        print("PASS Save to Disk + Replace and replacing the open original retain live PDF, editor focus, diagnostics, and the save baseline; Refresh preserves unsaved edits")
    }
}
