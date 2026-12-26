import AppKit
import Foundation
import Observation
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

struct OpenDocument: Identifiable, Sendable {
    var id: UUID
    var path: ProjectPath
    var text: String { didSet { updateDirtyState() } }
    var snapshot: FileSnapshot? { didSet { updateDirtyState() } }
    var generation: UInt64
    let baseline: String
    let requiresInitialSave: Bool
    var name: String { path.name }
    private(set) var isDirty = false

    // Compare literal bytes only when either side changes, not when a view
    // requests a title or the window asks about other tabs during typing.
    private mutating func updateDirtyState() {
        isDirty = (snapshot == nil && requiresInitialSave) || !matches(snapshot?.text ?? baseline)
    }

    func matches(_ other: String) -> Bool {
        // Most keystrokes change byte count. Don't walk the entire common
        // prefix of a long manuscript for insertions or deletions near EOF.
        var current = text, candidate = other
        return current.withUTF8 { a in
            candidate.withUTF8 { b in
                a.count == b.count && (a.baseAddress == b.baseAddress || a.elementsEqual(b))
            }
        }
    }

    init(id: UUID = UUID(), path: ProjectPath, text: String, snapshot: FileSnapshot? = nil, requiresInitialSave: Bool = false) {
        self.id = id
        self.path = path
        self.text = text
        self.snapshot = snapshot
        self.generation = 0
        self.baseline = text
        self.requiresInitialSave = requiresInitialSave
        updateDirtyState()
    }
}

struct DocumentTab: Identifiable, Equatable {
    let id: UUID
    let path: ProjectPath
    let isDirty: Bool
    var name: String { path.name }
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
@Observable
final class WorkspaceModel {
    let preferences: StudioPreferences
    let templateCatalog: TemplateCatalog
    let compiler: CompilerService
    let recoveryStore: DraftRecoveryStore
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored var onWindowChange: (() -> Void)?

    var presentsWelcome = true {
        didSet {
            guard presentsWelcome != oldValue else { return }
            onWindowChange?()
            if presentsWelcome {
                presentation.end()
                cancelEditorFollow()
                preview.cancelSourcePicking()
            }
        }
    }
    var presentsSettings = false
    private(set) var exportsWholeProject = false
    var isExporting = false
    var layout: WorkspaceLayout = .split {
        didSet {
            if layout != .split { cancelEditorFollow() }
            if layout == .editor { preview.cancelSourcePicking() }
        }
    }
    private(set) var followsEditorInPreview = true
    var navigator: NavigatorMode = .files
    var sidebarVisible = true
    var fileFilter = ""
    var searchQuery = "" { didSet { if oldValue != searchQuery { updateSearch() } } }
    var searchCaseSensitive = false { didSet { if oldValue != searchCaseSensitive { updateSearch() } } }
    var searchEntireProject = true { didSet { if oldValue != searchEntireProject { updateSearch() } } }
    var searchFocusRequest = UUID()
    var replacement = ""
    var activeDocumentID: UUID?
    // Chrome observes just the lightweight tab projection. Editing an already
    // dirty buffer doesn't invalidate the toolbar, tab strip or file rows.
    private(set) var tabs: [DocumentTab] = []
    var documents: [OpenDocument] = [] {
        didSet {
            let unchanged = tabs.elementsEqual(documents) { tab, file in
                tab.id == file.id && tab.path == file.path && tab.isDirty == file.isDirty
            }
            guard !unchanged else { return }
            tabs = documents.map { DocumentTab(id: $0.id, path: $0.path, isDirty: $0.isDirty) }
        }
    }
    var project: TypstProject?
    var files: [ProjectPath] = []
    var entry: ProjectPath?
    private(set) var outline: [OutlineItem] = [] { didSet { updateActiveHeading() } }
    private(set) var activeOutlineLine: Int?
    @ObservationIgnored private(set) var selection = EditorPosition(line: 1, column: 1) {
        didSet { if selection.line != oldValue.line { updateActiveHeading() } }
    }
    private(set) var wordCount = 0
    private(set) var jump: EditorJump?
    private(set) var editorFocusRequest: UUID?
    private(set) var searchGroups: [SearchGroup] = []
    private(set) var searchTruncated = false
    private(set) var searching = false
    private(set) var loadingProject = false
    private(set) var downloadingTemplateProject = false
    private(set) var diagnosticMessage: String?
    private(set) var diagnostics: [CompilerDiagnostic] = []
    private(set) var pdf: PDFSnapshot?
    private(set) var typesetStatus: TypesetStatus = .idle
    private(set) var engineVersion: String?
    private(set) var toastMessage: ToastMessage?
    private(set) var sessionID = UUID()
    var recoveryRecords: [DraftRecoveryRecord] = []
    var recoveryStoreMessage: String?

    @ObservationIgnored var journalGenerations: [UUID: UInt64] = [:]
    @ObservationIgnored var recoveryIO: Task<Void, Never>?
    @ObservationIgnored var recoveryCleanupID: UUID?
    @ObservationIgnored var recoveryRefreshID = UUID()

    let preview = PreviewCommands()
    let presentation = PresentationController()
    @ObservationIgnored private var compilation = CompileScheduler()
    private var isStudioSample = false
    @ObservationIgnored private var loadID = UUID()
    @ObservationIgnored private var fileOpenID = UUID()
    @ObservationIgnored private var listingID = UUID()
    @ObservationIgnored private var syncID = UUID()
    @ObservationIgnored private var editorFollow: Task<Void, Never>?
    @ObservationIgnored private var followRequest: FollowRequest?
    @ObservationIgnored private var pendingFollowInteraction: UInt64?
    @ObservationIgnored private var reverseJumpID: UUID?
    @ObservationIgnored private var deferredCompile: Task<Void, Never>?
    @ObservationIgnored private var queuedAutomaticCompile = false
    @ObservationIgnored private var deferredAnalysis: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var toastTask: Task<Void, Never>?
    @ObservationIgnored var autoSaveTimer: Task<Void, Never>?
    @ObservationIgnored var finishingClose = false
    let autoSaveMinute: Duration
    @ObservationIgnored var saveTasks: [UUID: Task<Bool, Never>] = [:]
    var saveIssues: [UUID: String] = [:]

    var autoSaveIssue: String? {
        let issues = tabs.compactMap { saveIssues[$0.id] }
        return issues.isEmpty ? nil : issues.joined(separator: "\n")
    }
    var needsClosePermission: Bool { hasUnsavedChanges || !saveTasks.isEmpty || recoveryIO != nil }

    private struct FollowRequest: Equatable {
        let ticket: UUID
        let documentID: UUID
        let position: EditorPosition
        let interaction: UInt64
    }

    var root: URL? { project?.root }
    var activeDocument: OpenDocument? { documents.first { $0.id == activeDocumentID } }
    var activeTabPath: ProjectPath? { tabs.first { $0.id == activeDocumentID }?.path }
    var hasDocuments: Bool { !tabs.isEmpty }
    var hasUnsavedChanges: Bool { documents.contains(where: \.isDirty) }
    var canExport: Bool {
        guard case .success = typesetStatus, let pdf else { return false }
        return pdf.revision == compilation.revision
    }
    var isPreviewCurrent: Bool { canExport }
    var canPickSource: Bool {
        isPreviewCurrent && layout != .editor && !presentsWelcome && preview.displayedTicket == pdf?.id
    }
    var issueCount: Int { diagnostics.count + (diagnosticMessage == nil ? 0 : 1) }
    var projectName: String {
        if let root { return root.lastPathComponent.isEmpty ? root.path : root.lastPathComponent }
        return isStudioSample ? "Studio sample" : "Untitled project"
    }
    private func updateActiveHeading() {
        let headings = outline
        var lo = 0, hi = headings.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if headings[mid].line <= selection.line { lo = mid + 1 } else { hi = mid }
        }
        let line = lo == 0 ? nil : headings[lo - 1].line
        if activeOutlineLine != line { activeOutlineLine = line }
    }

    init(preferences: StudioPreferences, templateDirectory: URL?, compiler: CompilerService = CompilerService(),
         recoveryStore: DraftRecoveryStore? = DraftRecoveryStore.standardDirectory.map(DraftRecoveryStore.init(directory:)),
         autoSaveMinute: Duration = .seconds(60)) {
        self.autoSaveMinute = autoSaveMinute
        self.preferences = preferences
        self.templateCatalog = TemplateCatalog(directory: templateDirectory)
        self.compiler = compiler
        self.recoveryStore = recoveryStore ?? DraftRecoveryStore(directory:
            FileManager.default.temporaryDirectory.appendingPathComponent("Quillframe-Recovery", isDirectory: true))
        Task { await refreshRecoveryRecords() }
    }

    func openWorkspace(_ url: URL, replacingConfirmed: Bool = false, beforeError: (() -> Void)? = nil) {
        let request = UUID()
        loadID = request
        loadingProject = true
        let editing = documents.map(\.generation)
        let baselines = documents.map(\.snapshot)
        let pending = Array(saveTasks.values)
        Task { [weak self] in
            for save in pending { _ = await save.value }
            let result = await Task.detached(priority: .userInitiated) { () -> Result<LoadedProject, Error> in
                Result { try LoadedProject(url) }
            }.value
            guard let self, request == loadID else { return }
            loadingProject = false
            switch result {
            case let .success(loaded):
                if !saveTasks.isEmpty || baselines != documents.map(\.snapshot) ||
                    (hasUnsavedChanges && (!replacingConfirmed || editing != documents.map(\.generation))) {
                    withClosePermission { [weak self] in
                        guard let self, request == self.loadID else { return }
                        // Save in the prompt may have replaced the very file we just read.
                        self.openWorkspace(url, replacingConfirmed: true, beforeError: beforeError)
                    }
                } else {
                    install(loaded)
                }
            case let .failure(error):
                beforeError?()
                showError(error, title: "Couldn’t open project")
            }
        }
    }

    func openTemplate(_ template: DocumentTemplate = .defaultForNewDocument) {
        guard !downloadingTemplateProject else { return }
        guard case let .text(filename, source) = template.content else {
            chooseCUCSlideProjectFolder()
            return
        }
        let request = UUID()
        loadID = request
        loadingProject = false
        withClosePermission { [weak self] in
            guard let self, request == self.loadID else { return }
            do {
                let path = try ProjectPath(filename)
                let isSample = template.id == DocumentTemplate.studio.id
                let needsSave = !isSample && template.id != DocumentTemplate.blank.id
                beginSession(project: nil, file: OpenDocument(path: path, text: source,
                    requiresInitialSave: needsSave), files: [path], studioSample: isSample)
            } catch { showError(error) }
        }
    }

    func recover(_ record: DraftRecoveryRecord) {
        guard !loadingProject, recoveryRecords.contains(record),
              let path = try? ProjectPath(record.sourceName), path.isTypst else { return }
        withClosePermission { [weak self] in
            guard let self else { return }
            // Reopen as a draft, never bind a recovered buffer to a disk revision
            // that may have changed since the crash.
            var draft = OpenDocument(id: record.id, path: path, text: record.text, requiresInitialSave: true)
            draft.generation = record.generation
            beginSession(project: nil, file: draft, files: [path])
            recoveryRecords.removeAll { $0.id == record.id }
            journalGenerations[record.id] = record.generation
            announce("Opened recovery copy. Save to choose a location.", icon: "clock.arrow.circlepath")
        }
    }

    func createCUCSlideProject(in parent: URL) {
        guard !downloadingTemplateProject else { return }
        let request = loadID
        let session = sessionID
        downloadingTemplateProject = true
        Task { [weak self] in
            guard let self else { return }
            defer { downloadingTemplateProject = false }
            do {
                let directory = try await CUCSlideProject.install(in: parent)
                // Don't replace a workspace the user opened during the download.
                if request == loadID, session == sessionID { openWorkspace(directory) }
                else { announce("Created \(directory.lastPathComponent)") }
            } catch { showError(error, title: "Couldn’t create CUC Slides") }
        }
    }

    private func install(_ loaded: LoadedProject) {
        let file = OpenDocument(path: loaded.project.entry, text: loaded.snapshot.text, snapshot: loaded.snapshot)
        // The navigator can arrive after the editor and initial compile. Its
        // directory walk must not delay typing, even for a standalone file.
        beginSession(project: loaded.project, file: file, files: [file.path], wholeProject: loaded.openedDirectory)
        loadFileList(for: loaded.project)
        preferences.remember(loaded.originalURL, title: loaded.originalURL.lastPathComponent)
        if preferences.remembersSystemRecents { NSDocumentController.shared.noteNewRecentDocumentURL(loaded.originalURL) }
    }

    private func beginSession(project: TypstProject?, file: OpenDocument, files: [ProjectPath],
                              wholeProject: Bool = false, studioSample: Bool = false) {
        presentation.end()
        finishAutoSaveSession()
        isStudioSample = studioSample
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
        navigator = studioSample ? .outline : .files
        fileFilter = ""
        if layout == .preview { layout = .split }
        presentsWelcome = false
        setActive(file.id)
        restartAutoSaveTimer()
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
        cancelEditorFollow()
        preview.cancelReveal()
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
        guard let index = documents.firstIndex(where: { $0.id == id }), !documents[index].matches(text) else { return }
        var document = documents[index]
        document.text = text
        document.generation &+= 1
        documents[index] = document
        if let window {
            let dirty = hasUnsavedChanges
            if window.isDocumentEdited != dirty { window.isDocumentEdited = dirty }
        }
        reverseJumpID = nil
        if !documents[index].isDirty && saveTasks[id] == nil { clearSavedState(documents[index]) }
        invalidateCompile(schedule: preferences.settings.liveTypesetting)
        if activeDocumentID == id { analyze() }
        queueEditorFollow()
        updateSearch()
    }

    func reportSelection(_ position: EditorPosition, in id: UUID, interaction: UInt64) {
        guard activeDocumentID == id else { return }
        if let reverseJumpID, jump?.id == reverseJumpID, jump?.line == position.line, jump?.column == position.column {
            self.reverseJumpID = nil
            if selection != position { selection = position }
            return
        }
        guard selection != position else { return }
        selection = position
        // The editor batches selection callbacks onto the next run-loop turn.
        // A PDF action after the original caret event still has priority.
        guard interaction == preview.interactionRevision else { return }
        syncID = UUID()
        reverseJumpID = nil
        preview.cancelReveal()
        queueEditorFollow()
    }

    func navigate(to path: ProjectPath, target: EditorJump? = nil, enginePosition: (line: Int, byteColumn: Int)? = nil,
                  while isCurrent: @escaping () -> Bool = { true }) {
        guard isCurrent() else { return }
        reverseJumpID = nil
        func applyNavigation(in text: String) {
            if let enginePosition {
                let column = SourceCoordinates.scalarColumn(fromUTF8: enginePosition.byteColumn, line: enginePosition.line, in: text)
                let target = EditorJump(line: enginePosition.line, column: column)
                reverseJumpID = target.id
                apply(target)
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
            guard currentSession == sessionID, request == fileOpenID, isCurrent() else { return }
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
        if let save = saveTasks[id] {
            Task { _ = await save.value; closeTab(id) }
            return
        }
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
        clearSavedState(documents[index])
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
        presentation.end()
        finishAutoSaveSession()
        isStudioSample = false
        sessionID = UUID()
        loadID = UUID()
        fileOpenID = UUID()
        loadingProject = false
        deferredAnalysis?.cancel()
        deferredAnalysis = nil
        toastTask?.cancel()
        toastTask = nil
        toastMessage = nil
        documents = []
        files = []
        fileFilter = ""
        activeDocumentID = nil
        outline = []
        wordCount = 0
        selection = EditorPosition(line: 1, column: 1)
        jump = nil
        editorFocusRequest = nil
        syncID = UUID()
        reverseJumpID = nil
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

    func attachSavedDraft(_ id: UUID, in root: URL, snapshot: FileSnapshot) {
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        isStudioSample = false
        project = TypstProject(root: root, entry: snapshot.path)
        documents[index].path = snapshot.path
        documents[index].snapshot = snapshot
        clearSavedState(documents[index])
        entry = snapshot.path
        files = [snapshot.path]
        setActive(id)
        refreshProject(reloadingCleanTabs: false)
    }

    private func loadFileList(for project: TypstProject) {
        let token = UUID()
        listingID = token
        let session = sessionID
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result { try ProjectStore.listFiles(in: project.root) }
            }.value
            guard let self, session == sessionID, token == listingID, root == project.root else { return }
            switch result {
            case .success(var paths):
                if !paths.contains(project.entry) { paths.insert(project.entry, at: 0) }
                if paths != files { files = paths }
            case .failure(let error):
                announce("Couldn’t list the project: \(error.localizedDescription)", icon: "exclamationmark.triangle")
            }
        }
    }

    func refreshProject(reloadingCleanTabs: Bool = true) {
        guard let root else { requestCompile(); return }
        listingID = UUID() // Supersede the initial directory walk.
        let token = sessionID
        let candidates = reloadingCleanTabs ? documents.filter { !$0.isDirty && $0.snapshot != nil && saveTasks[$0.id] == nil } : []
        Task {
            let result = await Task.detached(priority: .utility) {
                let paths = Result { try ProjectStore.listFiles(in: root) }
                let snapshots = candidates.compactMap { document -> (OpenDocument, FileSnapshot)? in
                    guard let snapshot = try? ProjectStore.read(document.path, in: root) else { return nil }
                    return (document, snapshot)
                }
                return (paths, snapshots)
            }.value
            guard token == sessionID, self.root == root else { return }
            if case let .success(paths) = result.0 { files = paths }
            for (before, refreshed) in result.1 {
                guard let index = documents.firstIndex(where: { $0.id == before.id && $0.path == before.path }),
                      saveTasks[before.id] == nil, documents[index].generation == before.generation,
                      !documents[index].isDirty, documents[index].snapshot == before.snapshot else { continue }
                edit(refreshed.text, in: before.id)
                documents[index].snapshot = refreshed
            }
            window?.isDocumentEdited = hasUnsavedChanges
            if reloadingCleanTabs {
                recompileWorkspace()
            } else {
                updateSearch()
            }
            if case let .failure(error) = result.0 { showError(error, title: "Couldn’t refresh the project") }
        }
        // A slow or failed file listing must not prevent compilation after saving.
        if !reloadingCleanTabs { recompileWorkspace() }
    }

    func recompileWorkspace() {
        updateSearch()
        invalidateCompile(schedule: false)
        requestCompile()
    }

    func applySettings(_ new: StudioSettings, from old: StudioSettings) {
        if new.autoSaveEnabled != old.autoSaveEnabled || new.autoSaveIntervalMinutes != old.autoSaveIntervalMinutes {
            restartAutoSaveTimer()
        }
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
        cancelEditorFollow()
        preview.cancelSourcePicking()
        preview.cancelReveal()
        let revision = compilation.invalidate()
        if !diagnostics.isEmpty { diagnostics = [] }
        if diagnosticMessage != nil { diagnosticMessage = nil }
        // Let isolated keys through quickly. If another key arrives while
        // waiting or compiling, coalesce the burst rather than feeding PDFKit
        // intermediate versions. Expensive documents get more breathing room.
        let delay: Duration
        switch typesetStatus {
        case .scheduled, .compiling: delay = .milliseconds(48)
        case .success(let ms) where ms > 80: delay = .milliseconds(64)
        default: delay = .milliseconds(12)
        }
        let status: TypesetStatus = entry == nil ? .idle : schedule ? .scheduled : .outdated
        if typesetStatus != status { typesetStatus = status }
        if schedule {
            deferredCompile = Task { [weak self] in
                try? await Task.sleep(for: delay)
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
        // Submit before the first AppKit layout blocks this actor. Only the
        // immutable request leaves the actor; acceptance remains ticket-gated.
        let work = Task.detached(priority: .userInitiated) { [compiler] in
            try await compiler.compile(request, ticket: ticket.id)
        }
        Task { [weak self] in
            let result = await work.result
            guard let self else { return }
            if compilation.finish(ticket) { accept(result, at: ticket.revision) }
            startRequestedCompile()
        }
    }

    private func accept(_ result: Result<CompileResult, Error>, at revision: UInt64) {
        switch result {
        case let .success(output):
            if diagnostics != output.diagnostics { diagnostics = output.diagnostics }
            if let bytes = output.pdf {
                pdf = PDFSnapshot(id: output.ticket, revision: revision, data: bytes, pageCount: output.pageCount)
                typesetStatus = .success(output.elapsedMs)
                resolveEditorFollow()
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

    func setPreviewFollowing(_ enabled: Bool) {
        guard followsEditorInPreview != enabled else { return }
        followsEditorInPreview = enabled
        if enabled { queueEditorFollow() }
        else { cancelEditorFollow() }
    }

    private var canFollowEditor: Bool { followsEditorInPreview && layout == .split && !presentsWelcome }

    private func cancelEditorFollow() {
        pendingFollowInteraction = nil
        followRequest = nil
        preview.cancelFollow()
    }

    private func queueEditorFollow() {
        cancelEditorFollow()
        guard canFollowEditor else { return }
        pendingFollowInteraction = preview.interactionRevision
        resolveEditorFollow()
    }

    private func resolveEditorFollow() {
        guard canFollowEditor, let interaction = pendingFollowInteraction, interaction == preview.interactionRevision else {
            cancelEditorFollow()
            return
        }
        guard isPreviewCurrent, let pdf, let id = activeDocumentID else { return }
        pendingFollowInteraction = nil
        followRequest = FollowRequest(ticket: pdf.id, documentID: id, position: selection, interaction: interaction)
        startEditorFollow()
    }

    private func startEditorFollow() {
        guard editorFollow == nil, followRequest != nil else { return }
        // Coalesce caret changes. Keep at most one lookup on the same native
        // queue as typesetting, including when a lookup has been superseded.
        editorFollow = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(30))
            guard let self else { return }
            defer { editorFollow = nil; startEditorFollow() }
            guard let request = followRequest, canFollowEditor, isPreviewCurrent, pdf?.id == request.ticket,
                  preview.interactionRevision == request.interaction,
                  let document = activeDocument, document.id == request.documentID else {
                followRequest = nil
                return
            }
            // Finding the preceding nonblank line can scan the whole buffer.
            // Keep that scan off the main actor and drop superseded lookups.
            let anchor = await Task.detached(priority: .userInitiated) { [text = document.text] in
                SourceCoordinates.previewAnchor(line: request.position.line, column: request.position.column, in: text)
            }.value
            guard followRequest == request, preview.interactionRevision == request.interaction else { return }
            let target = try? await compiler.reveal(path: document.path.relativePath, line: anchor.line,
                                                    column: anchor.column, for: request.ticket)
            guard followRequest == request else { return }
            followRequest = nil
            guard canFollowEditor, activeDocumentID == request.documentID, selection == request.position, isPreviewCurrent,
                  pdf?.id == request.ticket, preview.interactionRevision == request.interaction, let target else { return }
            preview.requestReveal(target, for: request.ticket, followsEditor: true)
        }
    }

    func synchronizeToPreview() {
        guard let document = activeDocument, let pdf, isPreviewCurrent else {
            announce("Typeset the current source before syncing", icon: "scope")
            return
        }
        cancelEditorFollow()
        let request = selection
        let token = UUID()
        syncID = token
        Task {
            let column = await Task.detached(priority: .userInitiated) { [text = document.text] in
                SourceCoordinates.utf8Column(fromScalar: request.column, line: request.line, in: text)
            }.value
            guard syncID == token, activeDocumentID == document.id, self.pdf?.id == pdf.id, isPreviewCurrent else { return }
            let target = try? await compiler.reveal(path: document.path.relativePath, line: request.line, column: column, for: pdf.id)
            guard syncID == token, activeDocumentID == document.id, selection == request,
                  self.pdf?.id == pdf.id, isPreviewCurrent, !presentsWelcome else { return }
            guard let target else { announce("No rendered element on this line", icon: "scope"); return }
            if layout == .editor { layout = .split }
            preview.requestReveal(target, for: pdf.id)
        }
    }

    func toggleSourcePicking() {
        if preview.isPickingSource {
            preview.cancelSourcePicking()
        } else if canPickSource {
            cancelEditorFollow()
            preview.cancelReveal()
            syncID = UUID()
            preview.beginSourcePicking()
        }
    }

    func synchronizeToSource(_ target: PreviewLocation, displayedTicket: UUID) {
        guard canPickSource, pdf?.id == displayedTicket else {
            announce("Typeset the current source before syncing", icon: "scope")
            return
        }
        preview.cancelSourcePicking()
        preview.userNavigated()
        cancelEditorFollow()
        preview.cancelReveal()
        let token = UUID()
        let active = activeDocumentID
        syncID = token
        let stillCurrent = { [weak self] in
            guard let self else { return false }
            return syncID == token && activeDocumentID == active && canPickSource && pdf?.id == displayedTicket
        }
        Task {
            let position = try? await compiler.source(at: target, for: displayedTicket)
            guard stillCurrent() else { return }
            guard let position, let path = try? ProjectPath(position.path) else {
                announce("No project source at this point", icon: "scope")
                return
            }
            navigate(to: path, enginePosition: (position.line, position.column), while: stillCurrent)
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
            if !searchGroups.isEmpty { searchGroups = [] }
            if searchTruncated { searchTruncated = false }
            if searching { searching = false }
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
            if outline != result.0 { outline = result.0 }
            if wordCount != result.1 { wordCount = result.1 }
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
    let originalURL: URL
    let openedDirectory: Bool

    init(_ url: URL) throws {
        let selection = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        openedDirectory = selection.isDirectory == true && selection.isSymbolicLink != true
        project = try ProjectStore.open(url)
        snapshot = try ProjectStore.read(project.entry, in: project.root)
        originalURL = url
    }
}
