import AppKit
import Foundation
import QuillframeWorkspace
import UniformTypeIdentifiers

enum UnsavedChoice { case save, discard, cancel }

private enum DocumentActionError: LocalizedError {
    case locationOutsideProject
    case openDestinationHasEdits(String)
    case previewChanged

    var errorDescription: String? {
        switch self {
        case .locationOutsideProject: "Choose a location inside the current project."
        case .openDestinationHasEdits(let name): "‘\(name)’ is open with unsaved edits. Choose a different destination, or save those edits first."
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

    func chooseCUCSlideProjectFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose a Location for CUC Slides"
        panel.prompt = "Download & Create"
        panel.message = "Quillframe will download the original theme and images from GitHub into a new CUC Slides folder here."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        present(panel) { [weak self, weak panel] response in
            guard response == .OK, let parent = panel?.url else { return }
            self?.createCUCSlideProject(in: parent)
        }
    }

    func importTemplate(didAdd: @escaping (UUID) -> Void) {
        guard templateCatalog.canManage else { return }
        let panel = NSOpenPanel()
        panel.title = "Add Personal Template"
        panel.prompt = "Add Template"
        panel.message = "Choose a self-contained Typst (.typ) file. Quillframe saves a copy of its text, not its linked files."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [Self.typstType]
        present(panel) { [weak self, weak panel] response in
            guard let self, response == .OK, let url = panel?.url else { return }
            Task {
                do { didAdd(try await self.templateCatalog.add(from: url)) }
                catch { self.showError(error, title: "Couldn’t add template") }
            }
        }
    }

    func removeTemplate(_ id: UUID, name: String, didRemove: @escaping () -> Void) {
        guard templateCatalog.canManage else { return }
        let alert = NSAlert()
        alert.messageText = "Remove ‘\(name)’ from Personal Templates?"
        alert.informativeText = "Only the saved template copy will be removed. Your original file and documents are unchanged."
        alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: "Remove Template").hasDestructiveAction = true
        present(alert) { [weak self] response in
            guard let self, response == .alertSecondButtonReturn else { return }
            Task {
                do {
                    try await self.templateCatalog.remove(id)
                    didRemove()
                } catch { self.showError(error, title: "Couldn’t remove template") }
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
        let session = sessionID
        let unsaved = documents.filter { $0.isDirty || saveTasks[$0.id] != nil }.map(\.id)
        func saveNext(_ index: Int) {
            guard sessionID == session else { completion?(false); return }
            guard unsaved.indices.contains(index) else { completion?(!hasUnsavedChanges); return }
            saveDocument(unsaved[index]) { success in
                if success { saveNext(index + 1) }
                else { completion?(false) }
            }
        }
        saveNext(0)
    }

    func saveDocument(_ id: UUID, completion: @escaping (Bool) -> Void) {
        if let pending = saveTasks[id] {
            Task {
                _ = await pending.value
                saveDocument(id, completion: completion)
            }
            return
        }
        guard let document = documents.first(where: { $0.id == id }) else { completion(false); return }
        guard let root, let snapshot = document.snapshot else {
            saveAs(document, keepEditing: true, completion: completion)
            return
        }
        guard document.isDirty else { completion(true); return }
        let task = writeSource(document, root: root, snapshot: snapshot, automatic: false)
        Task {
            let saved = await task.value
            // Closing a tab after saving must not discard edits made during I/O.
            completion(saved && documents.first(where: { $0.id == id })?.isDirty == false)
        }
    }

    func saveActiveAsCopy() {
        if waitForSaves(then: { [weak self] in self?.saveActiveAsCopy() }) { return }
        guard let file = activeDocument else { return }
        saveAs(file, keepEditing: project == nil) { [weak self] success in
            if success { self?.announce("File saved") }
        }
    }

    private func saveAs(_ document: OpenDocument, keepEditing: Bool, completion: @escaping (Bool) -> Void) {
        let panel = NSSavePanel()
        panel.title = keepEditing ? "Save Typst Document" : "Save Typst Document As Copy"
        panel.prompt = "Save"
        if !keepEditing { panel.message = "Saving a separate copy keeps the current document open." }
        panel.canCreateDirectories = true
        panel.allowedContentTypes = [Self.typstType]
        panel.nameFieldStringValue = document.name
        panel.directoryURL = root
        let session = sessionID
        present(panel) { [weak self, weak panel] response in
            guard let self, let url = panel?.url, response == .OK, session == sessionID else { completion(false); return }
            do {
                try saveDocument(document.id, to: url, keepEditing: keepEditing)
                completion(true)
            } catch {
                showError(error, title: "Couldn’t save document")
                completion(false)
            }
        }
    }

    /// Called only after the save panel has accepted the destination, including any Replace confirmation.
    func saveDocument(_ id: UUID, to url: URL, keepEditing: Bool) throws {
        guard let source = documents.first(where: { $0.id == id }), !keepEditing || project == nil else {
            throw ProjectStoreError.invalidSelection
        }
        let parent = try ProjectStore.canonicalRoot(url.deletingLastPathComponent())
        var path = try ProjectPath(url.lastPathComponent)
        guard path.isTypst else { throw ProjectStoreError.unsupportedEntry(path.name) }
        let exists = FileManager.default.fileExists(atPath: url.path)
        if exists {
            // Use the actual on-disk spelling, including on case-insensitive volumes.
            let target = try ProjectStore.open(url)
            guard target.root == parent else { throw ProjectStoreError.notRegularFile(path.name) }
            path = target.entry
        }
        let destination = path.url(in: parent)
        let openIndex = root.flatMap { root in
            documents.firstIndex { $0.path.url(in: root).path.utf8.elementsEqual(destination.path.utf8) }
        }
        if let openIndex, documents[openIndex].id != id, documents[openIndex].isDirty {
            throw DocumentActionError.openDestinationHasEdits(documents[openIndex].name)
        }
        // An open nested file's snapshot is scoped to the project, not its immediate parent.
        let writeRoot = openIndex == nil ? parent : root ?? parent
        let writePath = openIndex.map { documents[$0].path } ?? path
        let snapshot: FileSnapshot
        if exists {
            let prior = try ProjectStore.read(writePath, in: writeRoot)
            snapshot = try ProjectStore.save(source.text, to: writePath, in: writeRoot, expected: prior)
        } else {
            snapshot = try ProjectStore.create(writePath, in: writeRoot, text: source.text)
        }

        if keepEditing {
            attachSavedDraft(id, in: parent, snapshot: snapshot)
        } else if let openIndex {
            // Replace must update the tab that shadows the target in the compiler's overlays.
            let target = documents[openIndex].id
            edit(snapshot.text, in: target)
            documents[openIndex].snapshot = snapshot
            clearSavedState(documents[openIndex])
            window?.isDocumentEdited = hasUnsavedChanges
            recompileWorkspace()
        } else if let root, destination.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/") {
            // A copy in the project may be a newly created or replaced include.
            refreshProject(reloadingCleanTabs: false)
        }
        preferences.remember(destination, title: path.name)
        if preferences.remembersSystemRecents { NSDocumentController.shared.noteNewRecentDocumentURL(destination) }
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
        if waitForSaves(then: { [weak self] in self?.reloadActive() }) { return }
        guard let root, let document = activeDocument else { return }
        func reload() {
            guard let index = documents.firstIndex(where: { $0.id == document.id }) else { return }
            do {
                let snapshot = try ProjectStore.read(document.path, in: root)
                edit(snapshot.text, in: document.id)
                documents[index].snapshot = snapshot
                clearSavedState(documents[index])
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

    private func waitForSaves(then action: @escaping () -> Void) -> Bool {
        guard !saveTasks.isEmpty else { return false }
        let pending = Array(saveTasks.values)
        let session = sessionID, active = activeDocumentID
        Task {
            for task in pending { _ = await task.value }
            if sessionID == session, activeDocumentID == active { action() }
        }
        return true
    }

    func withClosePermission(_ next: @escaping () -> Void, canceled: @escaping () -> Void = {}) {
        guard !finishingClose else { canceled(); return }
        let session = sessionID
        if let pending = saveTasks.values.first {
            Task {
                _ = await pending.value
                guard sessionID == session else { canceled(); return }
                withClosePermission(next, canceled: canceled)
            }
            return
        }
        func finish() {
            guard let cleanup = recoveryIO else { next(); return }
            let revisions = documents.map(\.generation)
            finishingClose = true
            Task {
                await cleanup.value
                finishingClose = false
                guard sessionID == session, revisions == documents.map(\.generation), saveTasks.isEmpty else { canceled(); return }
                next()
            }
        }
        guard hasUnsavedChanges else { finish(); return }
        confirmChanges { [weak self] choice in
            guard let self, sessionID == session else { canceled(); return }
            switch choice {
            case .save: saveAll { if $0 { finish() } else { canceled() } }
            case .discard:
                for file in documents { clearSavedState(file) }
                finish()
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
