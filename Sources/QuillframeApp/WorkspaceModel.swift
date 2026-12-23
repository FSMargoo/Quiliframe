import AppKit
import Foundation
import QuillframeCore
import QuillframeEditor
import QuillframeWorkspace
import SwiftUI

enum NavigatorMode: String, CaseIterable, Identifiable {
    case files = "Files", outline = "Outline", search = "Search", issues = "Issues"
    var id: Self { self }
    var icon: String {
        switch self {
        case .files: "folder"
        case .outline: "list.bullet.indent"
        case .search: "magnifyingglass"
        case .issues: "exclamationmark.triangle"
        }
    }
}

enum WorkspaceLayout: String, CaseIterable, Identifiable {
    case editor = "Editor", split = "Split View", preview = "Preview"
    var id: Self { self }
    var icon: String {
        switch self {
        case .editor: "rectangle"
        case .split: "rectangle.split.2x1"
        case .preview: "doc.richtext"
        }
    }
}

struct OpenDocument: Identifiable {
    let id: UUID
    var path: ProjectPath
    var text: String
    var snapshot: FileSnapshot?
    let baseline: String
    let requiresInitialSave: Bool
    var name: String { path.name }
    var isDirty: Bool {
        if let snapshot { return !snapshot.text.utf8.elementsEqual(text.utf8) }
        return requiresInitialSave || !baseline.utf8.elementsEqual(text.utf8)
    }

    init(id: UUID = UUID(), path: ProjectPath, text: String, snapshot: FileSnapshot? = nil, requiresInitialSave: Bool = false) {
        self.id = id
        self.path = path
        self.text = text
        self.snapshot = snapshot
        self.baseline = text
        self.requiresInitialSave = requiresInitialSave
    }
}

struct PDFSnapshot: Identifiable, Sendable {
    let id: UUID
    let revision: UInt64
    let data: Data
    let pageCount: Int
}

enum TypesetStatus: Equatable {
    case idle, scheduled, compiling, success(Double), outdated, failed, unavailable

    var label: String {
        switch self {
        case .idle: "Ready to typeset"
        case .scheduled: "Waiting for typing to pause"
        case .compiling: "Typesetting…"
        case .success: "Typeset successfully"
        case .outdated: "Preview out of date"
        case .failed: "Typeset failed"
        case .unavailable: "Engine unavailable"
        }
    }

    var icon: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .failed, .unavailable: "exclamationmark.circle.fill"
        case .compiling, .scheduled: "circle.dotted"
        case .outdated: "clock"
        case .idle: "circle"
        }
    }
}

struct SearchGroup: Identifiable {
    let path: ProjectPath
    let hits: [SearchHit]
    var id: ProjectPath { path }
}

struct ToastMessage: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let icon: String
}

@MainActor
final class WorkspaceModel: ObservableObject {
    let preferences: StudioPreferences
    let compiler: CompilerService
    weak var window: NSWindow?

    @Published var presentsWelcome = true
    @Published var presentsSettings = false
    @Published private(set) var exportsWholeProject = false
    @Published var isExporting = false
    @Published var layout: WorkspaceLayout = .split
    @Published var navigator: NavigatorMode = .files
    @Published var sidebarVisible = true
    @Published var fileFilter = ""
    @Published var searchQuery = "" { didSet { if oldValue != searchQuery { updateSearch() } } }
    @Published var searchCaseSensitive = false { didSet { if oldValue != searchCaseSensitive { updateSearch() } } }
    @Published var searchEntireProject = true { didSet { if oldValue != searchEntireProject { updateSearch() } } }
    @Published var searchFocusRequest = UUID()
    @Published var replacement = ""
    @Published var activeDocumentID: UUID?
    @Published var documents: [OpenDocument] = []
    @Published var project: TypstProject?
    @Published var files: [ProjectPath] = []
    @Published var entry: ProjectPath?
    @Published private(set) var outline: [OutlineItem] = []
    @Published private(set) var selection = EditorPosition(line: 1, column: 1)
    @Published private(set) var wordCount = 0
    @Published private(set) var jump: EditorJump?
    @Published private(set) var editorFocusRequest: UUID?
    @Published private(set) var searchGroups: [SearchGroup] = []
    @Published private(set) var searchTruncated = false
    @Published private(set) var searching = false
    @Published private(set) var loadingProject = false
    @Published private(set) var diagnosticMessage: String?
    @Published private(set) var diagnostics: [CompilerDiagnostic] = []
    @Published private(set) var pdf: PDFSnapshot?
    @Published private(set) var typesetStatus: TypesetStatus = .idle
    @Published private(set) var engineVersion: String?
    @Published private(set) var toastMessage: ToastMessage?
    @Published private(set) var sessionID = UUID()

    let preview = PreviewCommands()
    private var compilation = CompileScheduler()
    private var loadID = UUID()
    private var fileOpenID = UUID()
    private var syncID = UUID()
    private var deferredCompile: Task<Void, Never>?
    private var queuedAutomaticCompile = false
    private var deferredAnalysis: Task<Void, Never>?
    private var searchTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    var root: URL? { project?.root }
    var activeDocument: OpenDocument? { documents.first { $0.id == activeDocumentID } }
    var hasDocuments: Bool { !documents.isEmpty }
    var hasUnsavedChanges: Bool { documents.contains(where: \.isDirty) }
    var canExport: Bool {
        guard case .success = typesetStatus, let pdf else { return false }
        return pdf.revision == compilation.revision
    }
    var isPreviewCurrent: Bool { canExport }
    var issueCount: Int { diagnostics.count + (diagnosticMessage == nil ? 0 : 1) }
    var projectName: String {
        if let root { return root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent }
        return entry?.name == DocumentTemplate.studio.filename ? "Studio sample" : "Untitled project"
    }
    var activeOutlineLine: Int? {
        outline.last(where: { $0.line <= selection.line })?.line
    }

    init(preferences: StudioPreferences, compiler: CompilerService = CompilerService()) {
        self.preferences = preferences
        self.compiler = compiler
    }

    func openWorkspace(_ url: URL, replacingConfirmed: Bool = false) {
        let request = UUID()
        loadID = request
        loadingProject = true
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) { () -> Result<LoadedProject, Error> in
                Result { try LoadedProject(url) }
            }.value
            guard let self, request == loadID else { return }
            loadingProject = false
            switch result {
            case let .success(loaded):
                if replacingConfirmed {
                    install(loaded)
                } else {
                    withClosePermission { [weak self] in
                        guard let self, request == self.loadID else { return }
                        self.install(loaded)
                    }
                }
            case let .failure(error): showError(error, title: "Couldn’t open project")
            }
        }
    }

    func openTemplate(_ template: DocumentTemplate) {
        let request = UUID()
        loadID = request
        loadingProject = false
        withClosePermission { [weak self] in
            guard let self, request == self.loadID else { return }
            do {
                let path = try ProjectPath(template.filename)
                beginSession(project: nil, file: OpenDocument(path: path, text: template.source,
                    requiresInitialSave: template.id != DocumentTemplate.studio.id && !template.source.isEmpty), files: [path])
            } catch { showError(error) }
        }
    }

    private func install(_ loaded: LoadedProject) {
        let file = OpenDocument(path: loaded.project.entry, text: loaded.snapshot.text, snapshot: loaded.snapshot)
        beginSession(project: loaded.project, file: file, files: loaded.files, wholeProject: loaded.openedDirectory)
        preferences.remember(loaded.originalURL, title: loaded.originalURL.lastPathComponent)
        if preferences.remembersSystemRecents { NSDocumentController.shared.noteNewRecentDocumentURL(loaded.originalURL) }
    }

    private func beginSession(project: TypstProject?, file: OpenDocument, files: [ProjectPath], wholeProject: Bool = false) {
        sessionID = UUID()
        self.project = project
        self.exportsWholeProject = wholeProject
        self.files = files
        entry = file.path
        documents = [file]
        pdf = nil
        preview.reset()
        diagnostics = []
        diagnosticMessage = nil
        navigator = file.name == DocumentTemplate.studio.filename && project == nil ? .outline : .files
        fileFilter = ""
        if layout == .preview { layout = .split }
        presentsWelcome = false
        setActive(file.id)
        updateSearch()
        invalidateCompile(schedule: false)
        requestCompile()
    }

    func setActive(_ id: UUID) {
        guard let document = documents.first(where: { $0.id == id }) else { return }
        window?.isDocumentEdited = hasUnsavedChanges
        window?.title = "\(document.name) — Quillframe"
        window?.representedURL = root.map { document.path.url(in: $0) }
        focusEditor()
        guard activeDocumentID != id else { return }
        activeDocumentID = id
        outline = []
        wordCount = 0
        jump = nil
        selection = EditorPosition(line: 1, column: 1)
        analyze(immediately: true)
        if !searchEntireProject { updateSearch() }
    }

    func text(for id: UUID) -> String {
        documents.first(where: { $0.id == id })?.text ?? ""
    }

    func edit(_ text: String, in id: UUID) {
        guard let index = documents.firstIndex(where: { $0.id == id }), !documents[index].text.utf8.elementsEqual(text.utf8) else { return }
        documents[index].text = text
        window?.isDocumentEdited = hasUnsavedChanges
        invalidateCompile(schedule: preferences.settings.liveTypesetting)
        if activeDocumentID == id { analyze() }
        updateSearch()
    }

    func reportSelection(_ position: EditorPosition, in id: UUID) {
        guard activeDocumentID == id, selection.line != position.line || selection.column != position.column else { return }
        selection = position
    }

    func navigate(to path: ProjectPath, target: EditorJump? = nil, enginePosition: (line: Int, byteColumn: Int)? = nil) {
        func applyNavigation(in text: String) {
            if let enginePosition {
                let column = SourceCoordinates.scalarColumn(fromUTF8: enginePosition.byteColumn, line: enginePosition.line, in: text)
                apply(EditorJump(line: enginePosition.line, column: column))
            } else {
                apply(target)
            }
        }
        if let document = documents.first(where: { $0.path == path }) {
            fileOpenID = UUID()
            setActive(document.id)
            applyNavigation(in: document.text)
            return
        }
        guard let root else { return }
        if !path.isTypst {
            revealInFinder(path)
            return
        }
        let currentSession = sessionID
        let request = UUID()
        fileOpenID = request
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try ProjectStore.read(path, in: root) }
            }.value
            guard currentSession == sessionID, request == fileOpenID else { return }
            switch result {
            case let .success(snapshot):
                if let current = documents.first(where: { $0.path == path }) {
                    setActive(current.id)
                } else {
                    let document = OpenDocument(path: path, text: snapshot.text, snapshot: snapshot)
                    documents.append(document)
                    setActive(document.id)
                }
                applyNavigation(in: snapshot.text)
            case let .failure(error): showError(error, title: "Couldn’t read \(path.name)")
            }
        }
    }

    func setLayout(_ value: WorkspaceLayout) {
        guard layout != value else { return }
        layout = value
        if value == .preview {
            editorFocusRequest = nil
            window?.makeFirstResponder(nil)
        } else {
            focusEditor()
        }
    }

    func focusEditor() {
        guard !presentsWelcome, layout != .preview else { return }
        editorFocusRequest = UUID()
    }

    func apply(_ target: EditorJump?) {
        guard let target else { return }
        if layout == .preview { layout = .split }
        jump = target
        focusEditor()
    }

    func revealInFinder(_ path: ProjectPath) {
        guard let root else { return }
        do { NSWorkspace.shared.activateFileViewerSelecting([try ProjectStore.resolve(path, in: root)]) }
        catch { showError(error) }
    }

    func useAsEntry(_ path: ProjectPath) {
        guard path.isTypst, entry != path else { return }
        entry = path
        invalidateCompile(schedule: false)
        requestCompile()
        announce("Typeset entry set to \(path.name)", icon: "scope")
    }

    func closeTab(_ id: UUID) {
        guard let document = documents.first(where: { $0.id == id }) else { return }
        if documents.count == 1 {
            withClosePermission { [weak self] in self?.closeProject() }
            return
        }
        let remove: () -> Void = { [weak self] in self?.removeTab(id) }
        guard document.isDirty else { remove(); return }
        confirmChanges(title: "Save changes to \(document.name)?") { [weak self] choice in
            guard let self else { return }
            switch choice {
            case .save: saveDocument(id, completion: { if $0 { remove() } })
            case .discard: remove()
            case .cancel: break
            }
        }
    }

    private func removeTab(_ id: UUID) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        let losesEdits = documents[index].isDirty
        documents.remove(at: index)
        if activeDocumentID == id, !documents.isEmpty {
            setActive(documents[min(index, documents.count - 1)].id)
        }
        if losesEdits {
            invalidateCompile(schedule: preferences.settings.liveTypesetting)
            updateSearch()
        }
        window?.isDocumentEdited = hasUnsavedChanges
    }

    func closeProject() {
        sessionID = UUID()
        loadID = UUID()
        fileOpenID = UUID()
        loadingProject = false
        documents = []
        files = []
        activeDocumentID = nil
        entry = nil
        project = nil
        exportsWholeProject = false
        pdf = nil
        preview.reset()
        presentsWelcome = true
        window?.isDocumentEdited = false
        window?.title = "Quillframe"
        window?.representedURL = nil
        invalidateCompile(schedule: false)
        updateSearch()
    }

    func refreshProject() {
        guard let root else { requestCompile(); return }
        let token = sessionID
        Task {
            let result = await Task.detached(priority: .utility) { Result { try ProjectStore.listFiles(in: root) } }.value
            guard token == sessionID else { return }
            switch result {
            case let .success(paths):
                files = paths
                updateSearch()
                invalidateCompile(schedule: false)
                requestCompile()
            case let .failure(error): showError(error, title: "Couldn’t refresh the project")
            }
        }
    }

    func applySettings(_ new: StudioSettings, from old: StudioSettings) {
        if new.allowPackageDownloads != old.allowPackageDownloads {
            invalidateCompile(schedule: false)
            requestCompile()
        } else if new.liveTypesetting && !old.liveTypesetting {
            requestCompile()
        } else if !new.liveTypesetting && old.liveTypesetting {
            deferredCompile?.cancel()
            if queuedAutomaticCompile {
                compilation.cancelRequest()
                queuedAutomaticCompile = false
            }
            if typesetStatus == .scheduled { typesetStatus = .outdated }
        }
    }

    func requestCompile() { queueCompile(automatic: false) }

    private func queueCompile(automatic: Bool) {
        guard entry != nil else { return }
        deferredCompile?.cancel()
        // A later automatic request must not convert a queued ⌘Return into
        // work that can be cancelled by disabling LIVE.
        if !compilation.requested || !automatic { queuedAutomaticCompile = automatic }
        compilation.request()
        startRequestedCompile()
    }

    private func invalidateCompile(schedule: Bool) {
        deferredCompile?.cancel()
        queuedAutomaticCompile = false
        preview.cancelReveal()
        let revision = compilation.invalidate()
        if !diagnostics.isEmpty { diagnostics = [] }
        if diagnosticMessage != nil { diagnosticMessage = nil }
        let status: TypesetStatus = entry == nil ? .idle : schedule ? .scheduled : .outdated
        if typesetStatus != status { typesetStatus = status }
        if schedule {
            deferredCompile = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(72))
                guard !Task.isCancelled, let self, revision == compilation.revision,
                      preferences.settings.liveTypesetting else { return }
                queueCompile(automatic: true)
            }
        }
    }

    private func startRequestedCompile() {
        guard let entry, let ticket = compilation.begin() else { return }
        queuedAutomaticCompile = false
        if typesetStatus != .compiling { typesetStatus = .compiling }
        let request = CompileRequest(root: root?.path, entry: entry.relativePath,
            overlays: Dictionary(documents.map { ($0.path.relativePath, $0.text) }, uniquingKeysWith: { first, _ in first }),
            allowNetwork: preferences.settings.allowPackageDownloads)
        Task { [weak self, compiler] in
            let result: Result<CompileResult, Error>
            do { result = .success(try await compiler.compile(request, ticket: ticket.id)) }
            catch { result = .failure(error) }
            guard let self else { return }
            if compilation.finish(ticket) { accept(result, at: ticket.revision) }
            startRequestedCompile()
        }
    }

    private func accept(_ result: Result<CompileResult, Error>, at revision: UInt64) {
        switch result {
        case let .success(output):
            diagnostics = output.diagnostics
            if let bytes = output.pdf {
                pdf = PDFSnapshot(id: output.ticket, revision: revision, data: bytes, pageCount: output.pageCount)
                typesetStatus = .success(output.elapsedMs)
            } else {
                typesetStatus = .failed
                if diagnostics.isEmpty { diagnosticMessage = "No PDF was produced." }
            }
            if engineVersion == nil {
                Task { engineVersion = try? await compiler.prepare() }
            }
        case let .failure(error):
            typesetStatus = .unavailable
            diagnosticMessage = error.localizedDescription
        }
    }

    func synchronizeToPreview() {
        guard let document = activeDocument, let pdf, isPreviewCurrent else {
            announce("Typeset the current source before syncing", icon: "scope")
            return
        }
        let request = selection
        let token = UUID()
        syncID = token
        let column = SourceCoordinates.utf8Column(fromScalar: request.column, line: request.line, in: document.text)
        Task {
            let target = try? await compiler.reveal(path: document.path.relativePath, line: request.line, column: column, for: pdf.id)
            guard syncID == token, activeDocumentID == document.id, selection == request,
                  self.pdf?.id == pdf.id, isPreviewCurrent, !presentsWelcome else { return }
            guard let target else { announce("No rendered element on this line", icon: "scope"); return }
            if layout == .editor { layout = .split }
            preview.requestReveal(target, for: pdf.id)
        }
    }

    func synchronizeToSource(_ target: PreviewLocation, displayedTicket: UUID) {
        guard let pdf, pdf.id == displayedTicket, isPreviewCurrent else { return }
        let token = UUID()
        let active = activeDocumentID
        syncID = token
        Task {
            let position = try? await compiler.source(at: target, for: pdf.id)
            guard syncID == token, activeDocumentID == active, preview.displayedTicket == displayedTicket,
                  self.pdf?.id == pdf.id, isPreviewCurrent, !presentsWelcome else { return }
            guard let position, let path = try? ProjectPath(position.path) else {
                announce("No project source at this point", icon: "scope")
                return
            }
            navigate(to: path, enginePosition: (position.line, position.column))
        }
    }

    func openDiagnostic(_ item: CompilerDiagnostic) {
        guard let name = item.path, let path = try? ProjectPath(name) else { return }
        navigate(to: path, enginePosition: item.line.map { ($0, item.column ?? 1) })
    }

    func editorDiagnostics(for document: OpenDocument) -> [EditorDiagnostic] {
        diagnostics.compactMap { item in
            guard item.path == document.path.relativePath, let line = item.line else { return nil }
            let column = SourceCoordinates.scalarColumn(fromUTF8: item.column ?? 1, line: line, in: document.text)
            return EditorDiagnostic(line: line, column: column,
                severity: item.severity == .error ? .error : .warning, message: item.message)
        }
    }

    func showFind(project: Bool) {
        guard hasDocuments else { return }
        presentsWelcome = false
        searchEntireProject = project
        navigator = .search
        sidebarVisible = true
        searchFocusRequest = UUID()
    }

    func replaceAllInCurrentFile() {
        guard let document = activeDocument, !searchQuery.isEmpty else { return }
        let options: String.CompareOptions = searchCaseSensitive ? [.literal] : [.literal, .caseInsensitive]
        let updated = document.text.replacingOccurrences(of: searchQuery, with: replacement, options: options)
        guard document.text != updated else { announce("No replacements made", icon: "magnifyingglass"); return }
        edit(updated, in: document.id)
        announce("Replaced matches in \(document.name)")
    }

    private func updateSearch() {
        searchTask?.cancel()
        guard !searchQuery.isEmpty, hasDocuments else {
            searchGroups = []
            searchTruncated = false
            searching = false
            return
        }
        searching = true
        let query = searchQuery
        let matchCase = searchCaseSensitive
        let searchProject = searchEntireProject
        let local = searchProject ? documents : activeDocument.map { [$0] } ?? []
        let buffers = Dictionary(uniqueKeysWithValues: local.map { ($0.path, $0.text) })
        let searchRoot = searchProject ? root : nil
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(175))
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                var source = buffers
                var truncated = false
                if let searchRoot {
                    do {
                        for file in try ProjectStore.sources(in: searchRoot) where source[file.path] == nil {
                            source[file.path] = file.text
                        }
                    } catch { truncated = true }
                }
                var groups: [SearchGroup] = []
                var budget = 300
                for path in source.keys.sorted(by: { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }) {
                    if Task.isCancelled { break }
                    let hits = TypstText.search(query, in: source[path, default: ""], caseSensitive: matchCase, limit: budget + 1)
                    if !hits.isEmpty {
                        if hits.count > budget { truncated = true }
                        if budget > 0 { groups.append(SearchGroup(path: path, hits: Array(hits.prefix(budget)))) }
                        budget = max(0, budget - hits.count)
                        if truncated && budget == 0 { break }
                    }
                }
                return (groups, truncated)
            }
            let result = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard !Task.isCancelled, let self else { return }
            searchGroups = result.0
            searchTruncated = result.1
            searching = false
        }
    }

    private func analyze(immediately: Bool = false) {
        deferredAnalysis?.cancel()
        guard let document = activeDocument else { return }
        let text = document.text
        deferredAnalysis = Task { [weak self] in
            if !immediately { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            let result = await Task.detached(priority: .utility) {
                (TypstText.outline(in: text), text.split(whereSeparator: \.isWhitespace).count)
            }.value
            guard !Task.isCancelled, let self, activeDocumentID == document.id else { return }
            outline = result.0
            wordCount = result.1
        }
    }

    func announce(_ text: String, icon: String = "checkmark.circle") {
        toastTask?.cancel()
        let message = ToastMessage(text: text, icon: icon)
        toastMessage = message
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, toastMessage == message else { return }
            toastMessage = nil
        }
    }
}

private struct LoadedProject: Sendable {
    let project: TypstProject
    let snapshot: FileSnapshot
    let files: [ProjectPath]
    let originalURL: URL
    let openedDirectory: Bool

    init(_ url: URL) throws {
        let selection = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        openedDirectory = selection.isDirectory == true && selection.isSymbolicLink != true
        project = try ProjectStore.open(url)
        snapshot = try ProjectStore.read(project.entry, in: project.root)
        var paths = try ProjectStore.listFiles(in: project.root)
        if !paths.contains(project.entry) { paths.insert(project.entry, at: 0) }
        files = paths
        originalURL = url
    }
}
