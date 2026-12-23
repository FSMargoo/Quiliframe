import Foundation
import QuillframeCore
import QuillframeEditor

extension WorkspaceModel {
    /// Snapshot all the live buffers; neither compilation nor the active PDF is needed to suggest text.
    func completions(for query: EditorCompletionRequest) async throws -> [EditorCompletion] {
        guard let document = activeDocument, query.documentID == document.id, let entry,
              query.source.utf8.elementsEqual(document.text.utf8) else { return [] }
        let session = sessionID
        let request = CompletionRequest(root: root?.path, entry: entry.relativePath,
            overlays: Dictionary(documents.map { ($0.path.relativePath, $0.text) },
                                 uniquingKeysWith: { _, current in current }),
            path: document.path.relativePath, cursorByte: query.utf8Offset, explicit: query.explicit)
        let response = try await compiler.complete(request)
        try Task.checkCancellation()
        guard sessionID == session, activeDocumentID == query.documentID,
              let current = activeDocument?.text, current.utf8.elementsEqual(query.source.utf8),
              let replacement = response.replacementRange(in: query.source) else { return [] }
        return response.items.map { item in
            let insertion = item.insertion
            return EditorCompletion(label: item.label, insertionText: insertion.text,
                                    detail: item.detail, replacementRange: replacement, selection: insertion.selection)
        }
    }
}
