import AppKit
import Foundation
import QuillframeWorkspace
import UniformTypeIdentifiers

enum UnsavedChoice { case save, discard, cancel }

private enum DocumentActionError: LocalizedError {
    case locationOutsideProject
    case previewChanged

    var errorDescription: String? {
        switch self {
        case .locationOutsideProject: "Choose a location inside the current project."
        case .previewChanged: "Typeset the current source successfully before exporting."
        }
    }
}

extension WorkspaceModel {
    func openPanel(projectOnly: Bool = false) {
        let panel = NSOpenPanel()
        panel.title = projectOnly ? "Open Typst Project" : "Open Typst File or Project"
        panel.prompt = "Open"
        panel.canChooseFiles = !projectOnly
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = projectOnly ? [] : [Self.typstType]
        panel.directoryURL = root
        present(panel) { [weak self, weak panel] response in
            guard response == .OK, let url = panel?.url else { return }
            self?.openWorkspace(url)
        }
    }

    func createLocalFile(from template: DocumentTemplate) {
        let panel = NSSavePanel()
        panel.title = "Create Typst Document"
        panel.prompt = "Create"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [Self.typstType]
        panel.nameFieldStringValue = template.filename
        let session = sessionID
        present(panel) { [weak self, weak panel] response in
            guard let self, let url = panel?.url, response == .OK, session == sessionID else { return }
            self.withClosePermission { [weak self] in
                guard let self, session == self.sessionID else { return }
                do {
                    let parent = try ProjectStore.canonicalRoot(url.deletingLastPathComponent())
                    let path = try ProjectPath(url.lastPathComponent)
                    if FileManager.default.fileExists(atPath: url.path) {
                        let prior = try ProjectStore.read(path, in: parent)
                        _ = try ProjectStore.save(template.source, to: path, in: parent, expected: prior)
                    } else {
                        _ = try ProjectStore.create(path, in: parent, text: template.source)
                    }
                    self.openWorkspace(url, replacingConfirmed: true)
                } catch { self.showError(error, title: "Couldn’t create document") }
            }
        }
    }

    func saveActive() {
        guard let id = activeDocumentID else { return }
        saveDocument(id) { [weak self] success in
            if success { self?.announce("Changes saved") }
        }
    }

    func saveAll(completion: ((Bool) -> Void)? = nil) {
        let unsaved = documents.filter(\.isDirty).map(\.id)
        func saveNext(_ index: Int) {
            guard unsaved.indices.contains(index) else { completion?(true); return }
            saveDocument(unsaved[index]) { success in
                if success { saveNext(index + 1) }
                else { completion?(false) }
            }
        }
        saveNext(0)
    }

    func saveDocument(_ id: UUID, completion: @escaping (Bool) -> Void) {
        guard let document = documents.first(where: { $0.id == id }) else { completion(false); return }
        guard let root, let snapshot = document.snapshot else {
            saveAs(document, keepEditing: true, completion: completion)
            return
        }
        guard document.isDirty else { completion(true); return }
        do {
            let now = try ProjectStore.save(document.text, to: document.path, in: root, expected: snapshot)
            if let index = documents.firstIndex(where: { $0.id == id }) { documents[index].snapshot = now }
            window?.isDocumentEdited = hasUnsavedChanges
            completion(true)
        } catch {
            showError(error, title: "Couldn’t save \(document.name)")
            completion(false)
        }
    }

    func saveActiveAsCopy() {
        guard let file = activeDocument else { return }
        saveAs(file, keepEditing: project == nil) { [weak self] success in
            if success { self?.announce("File saved") }
        }
    }

    private func saveAs(_ document: OpenDocument, keepEditing: Bool, completion: @escaping (Bool) -> Void) {
        let panel = NSSavePanel()
        panel.title = keepEditing ? "Save Typst Document" : "Save Typst Document As Copy"
        panel.prompt = "Save"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [Self.typstType]
        panel.nameFieldStringValue = document.name
        panel.directoryURL = root
        let session = sessionID
        present(panel) { [weak self, weak panel] response in
            guard let self, let url = panel?.url, response == .OK, session == sessionID else { completion(false); return }
            do {
                let parent = try ProjectStore.canonicalRoot(url.deletingLastPathComponent())
                let path = try ProjectPath(url.lastPathComponent)
                let file: FileSnapshot
                if FileManager.default.fileExists(atPath: url.path) {
                    let prior = try ProjectStore.read(path, in: parent)
                    file = try ProjectStore.save(document.text, to: path, in: parent, expected: prior)
                } else {
                    file = try ProjectStore.create(path, in: parent, text: document.text)
                }
                if keepEditing {
                    project = try ProjectStore.open(url)
                    if let index = documents.firstIndex(where: { $0.id == document.id }) {
                        documents[index].path = path
                        documents[index].snapshot = file
                    }
                    entry = path
                    files = (try? ProjectStore.listFiles(in: parent)) ?? [path]
                    setActive(document.id)
                    refreshProject()
                }
                preferences.remember(url, title: path.name)
                NSDocumentController.shared.noteNewRecentDocumentURL(url)
                completion(true)
            } catch {
                showError(error, title: "Couldn’t save document")
                completion(false)
            }
        }
    }

    func addProjectFile() {
        guard let root else { saveActive(); return }
        let panel = NSSavePanel()
        panel.title = "New Typst File in Project"
        panel.prompt = "Create"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [Self.typstType]
        panel.nameFieldStringValue = "section.typ"
        panel.directoryURL = root
        let session = sessionID
        present(panel) { [weak self, weak panel] response in
            guard let self, let url = panel?.url, response == .OK, session == sessionID else { return }
            do {
                let parent = try ProjectStore.canonicalRoot(url.deletingLastPathComponent())
                let rootParts = root.pathComponents
                let pathParts = parent.pathComponents
                guard pathParts.starts(with: rootParts) else { throw DocumentActionError.locationOutsideProject }
                let name = (Array(pathParts.dropFirst(rootParts.count)) + [url.lastPathComponent]).joined(separator: "/")
                let path = try ProjectPath(name)
                let snapshot = try ProjectStore.create(path, in: root, text: "")
                let document = OpenDocument(path: path, text: snapshot.text, snapshot: snapshot)
                documents.append(document)
                setActive(document.id)
                refreshProject()
                navigator = .files
            } catch { showError(error, title: "Couldn’t create file") }
        }
    }

    func reloadActive() {
        guard let root, let document = activeDocument else { return }
        func reload() {
            guard let index = documents.firstIndex(where: { $0.id == document.id }) else { return }
            do {
                let snapshot = try ProjectStore.read(document.path, in: root)
                edit(snapshot.text, in: document.id)
                documents[index].snapshot = snapshot
                window?.isDocumentEdited = hasUnsavedChanges
                requestCompile()
                announce("Reloaded \(document.name)")
            } catch { showError(error, title: "Couldn’t reload file") }
        }
        guard document.isDirty else { reload(); return }
        let alert = NSAlert()
        alert.messageText = "Reload \(document.name) from disk?"
        alert.informativeText = "This discards the unsaved edits in this tab."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Reload from Disk").hasDestructiveAction = true
        present(alert) { if $0 == .alertSecondButtonReturn { reload() } }
    }

    func exportPDF() {
        guard let snapshot = pdf, canExport else {
            showError(DocumentActionError.previewChanged, title: "PDF not ready")
            return
        }
        let panel = NSSavePanel()
        panel.title = "Export Typeset PDF"
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = root
        let name = entry?.name ?? "document.typ"
        panel.nameFieldStringValue = (name as NSString).deletingPathExtension + ".pdf"
        present(panel) { [weak self, weak panel] response in
            guard let self, let url = panel?.url, response == .OK else { return }
            guard canExport, snapshot.id == pdf?.id else {
                showError(DocumentActionError.previewChanged, title: "PDF not ready")
                return
            }
            Task {
                do {
                    try await Task.detached(priority: .userInitiated) { try snapshot.data.write(to: url, options: .atomic) }.value
                    self.announce("Exported \(url.lastPathComponent)", icon: "square.and.arrow.up")
                } catch { self.showError(error, title: "Couldn’t export the PDF") }
            }
        }
    }

    func confirmChanges(title: String = "Save unsaved changes?", completion: @escaping (UnsavedChoice) -> Void) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Save your edits to disk before continuing, or discard the unsaved changes."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        present(alert) { response in
            switch response {
            case .alertFirstButtonReturn: completion(.save)
            case .alertThirdButtonReturn: completion(.discard)
            default: completion(.cancel)
            }
        }
    }

    func withClosePermission(_ next: @escaping () -> Void, canceled: @escaping () -> Void = {}) {
        guard hasUnsavedChanges else { next(); return }
        confirmChanges { [weak self] choice in
            guard let self else { canceled(); return }
            switch choice {
            case .save: saveAll { if $0 { next() } else { canceled() } }
            case .discard: next()
            case .cancel: canceled()
            }
        }
    }

    func showError(_ error: Error, title: String = "Something went wrong") {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        present(alert) { _ in }
    }

    func present(_ panel: NSSavePanel, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window, window.attachedSheet == nil { panel.beginSheetModal(for: window, completionHandler: completion) }
        else { panel.begin(completionHandler: completion) }
    }

    private func present(_ alert: NSAlert, completion: @escaping (NSApplication.ModalResponse) -> Void) {
        if let window, window.attachedSheet == nil { alert.beginSheetModal(for: window, completionHandler: completion) }
        else { completion(alert.runModal()) }
    }

    private static let typstType = UTType(filenameExtension: "typ") ?? UTType(exportedAs: "app.quillframe.typst-source", conformingTo: .plainText)
}
