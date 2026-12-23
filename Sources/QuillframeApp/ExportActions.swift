import AppKit
import Foundation
import QuillframeWorkspace
import UniformTypeIdentifiers

enum ExportCommand: String, CaseIterable, Identifiable {
    case revealPDF = "Reveal PDF in Finder…"
    case exportPDF = "Export PDF…"
    case emailPDF = "Email PDF…"
    case emailZIP = "Email project as Zip…"
    case exportZIP = "Export project as Zip…"
    case exportFolder = "Export project as folder…"

    var id: Self { self }
    var requiresPDF: Bool { self == .revealPDF || self == .exportPDF || self == .emailPDF }
}

extension WorkspaceModel {
    func performExport(_ command: ExportCommand) {
        guard !isExporting, hasDocuments else { return }
        switch command {
        case .exportPDF:
            exportPDF()
        case .revealPDF, .emailPDF:
            guard canExport, let pdf else { return }
            let name = exportDocumentStem + ".pdf"
            prepareTemporaryExport(named: name, command: command) { try pdf.data.write(to: $0, options: .atomic) }
        case .emailZIP, .exportZIP, .exportFolder:
            let payload = projectExportPayload()
            let stem = root.flatMap { _ in exportsWholeProject ? projectName : nil } ?? exportDocumentStem
            switch command {
            case .emailZIP:
                prepareTemporaryExport(named: stem + ".zip", command: command) { try payload.write(to: $0, asZIP: true) }
            case .exportZIP, .exportFolder:
                saveProjectExport(payload, named: stem, asZIP: command == .exportZIP)
            default: break
            }
        }
    }

    // An explicitly opened folder is the project boundary. When a single file is
    // chosen, its parent can be Documents/Home; include only the entry and open tabs.
    func projectExportPayload() -> ProjectExportPayload {
        let overlays = Dictionary(documents.map { ($0.path, $0.text) }, uniquingKeysWith: { _, recent in recent })
        return ProjectExportPayload(root: root, listWholeProject: exportsWholeProject,
                                    explicitPaths: Set(overlays.keys).union(entry.map { [$0] } ?? []), overlays: overlays)
    }

    private var exportDocumentStem: String {
        let stem = ((entry?.name ?? "document.typ") as NSString).deletingPathExtension
        return stem.isEmpty ? "document" : stem
    }

    private func saveProjectExport(_ payload: ProjectExportPayload, named name: String, asZIP: Bool) {
        let expectedSession = sessionID
        let scopeDescription = payload.root != nil && !payload.listWholeProject
            ? "Includes the entry and open tabs. Open the project folder to include other assets."
            : "Includes current edits to the project’s open files."
        let panel: NSSavePanel
        if asZIP {
            let save = NSSavePanel()
            save.title = "Export Project as Zip"
            save.allowedContentTypes = [.zip]
            save.nameFieldStringValue = name + ".zip"
            save.message = scopeDescription
            panel = save
        } else {
            let folder = NSOpenPanel()
            folder.title = "Export Project as a Folder"
            folder.canChooseFiles = false
            folder.canChooseDirectories = true
            folder.allowsMultipleSelection = false
            folder.message = "A new folder named ‘\(name) Export’ will be created here. \(scopeDescription)"
            panel = folder
        }
        panel.prompt = "Export"
        panel.canCreateDirectories = true
        // The selected project's parent, not inside a potentially broad project root.
        panel.directoryURL = root?.deletingLastPathComponent()
        present(panel) { [weak self, weak panel] response in
            guard let self, sessionID == expectedSession, response == .OK, let selected = panel?.url else { return }
            let url = asZIP ? selected : selected.appendingPathComponent(name + " Export", isDirectory: true)
            runExport(in: expectedSession, errorTitle: "Couldn’t export the project", write: {
                try payload.write(to: url, asZIP: asZIP)
                return url
            }) { model, url in
                model.announce("Exported \(url.lastPathComponent)", icon: "square.and.arrow.up")
            }
        }
    }

    private func prepareTemporaryExport(named name: String, command: ExportCommand,
                                        write: @escaping @Sendable (URL) throws -> Void) {
        runExport(in: sessionID, errorTitle: "Couldn’t prepare the export", write: {
            try TemporaryExport.make(named: name, write: write)
        }) { model, url in
            if command == .revealPDF {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
            guard let mail = NSSharingService(named: .composeEmail), mail.canPerform(withItems: [url]) else {
                model.showError(ExportActionError.noMail, title: "Couldn’t open a mail draft")
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return
            }
            mail.subject = url.deletingPathExtension().lastPathComponent
            // Compose only. The user chooses recipients and sends (if desired) in their mail app.
            mail.perform(withItems: [url])
        }
    }

    private func runExport(in expectedSession: UUID, errorTitle: String,
                           write: @escaping @Sendable () throws -> URL,
                           completion: @escaping (WorkspaceModel, URL) -> Void) {
        guard !isExporting else { return }
        isExporting = true
        Task {
            defer { isExporting = false }
            do {
                let url = try await Task.detached(priority: .userInitiated, operation: write).value
                if sessionID == expectedSession { completion(self, url) }
            } catch {
                if sessionID == expectedSession { showError(error, title: errorTitle) }
            }
        }
    }
}

struct ProjectExportPayload: Sendable {
    let root: URL?
    let listWholeProject: Bool
    let explicitPaths: Set<ProjectPath>
    let overlays: [ProjectPath: String]

    func write(to url: URL, asZIP: Bool) throws {
        var paths = explicitPaths
        if listWholeProject, let root { paths.formUnion(try ProjectStore.listFiles(in: root)) }
        let ordered = paths.sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }
        if asZIP { try ProjectExport.exportZIP(in: root, paths: ordered, overlays: overlays, to: url) }
        else { try ProjectExport.exportFolder(in: root, paths: ordered, overlays: overlays, to: url) }
    }
}

private enum TemporaryExport {
    static func make(named name: String, write: (URL) throws -> Void) throws -> URL {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("quillframe-export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let url = base.appendingPathComponent(name)
        do { try write(url); return url }
        catch { try? FileManager.default.removeItem(at: base); throw error }
        // On success Finder or the mail application may still be reading the staged file.
        // Keep it in the OS-managed temporary directory rather than deleting it on return.
    }
}

private enum ExportActionError: LocalizedError {
    case noMail
    var errorDescription: String? { "No compatible mail application is configured. The attachment is ready in Finder." }
}
