import AppKit
import Darwin
import PDFKit
import QuillframeCore
import QuillframeEditor
import QuillframeWorkspace

/// Exercises the shipped layout and AppKit responder chain without ordering a window on screen.
@MainActor
enum WorkbenchVerification {
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    final class ProbeWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        var onOrderOut: (() -> Void)?

        override func orderOut(_ sender: Any?) {
            onOrderOut?()
            super.orderOut(sender)
        }
    }

    static func run() async {
        do {
            try await check()
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Workbench verification failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func check() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quillframe-workbench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let templateDirectory = directory.appendingPathComponent("Personal Templates", isDirectory: true)
        let preferences = StudioPreferences(defaults: nil)
        let welcomeDelegate = StudioAppDelegate(started: ProcessInfo.processInfo.systemUptime, preferences: preferences,
                                                 templateDirectory: templateDirectory)
        let delegate = StudioAppDelegate(started: ProcessInfo.processInfo.systemUptime, preferences: preferences,
                                          templateDirectory: templateDirectory)
        let model = delegate.model
        let welcome = welcomeDelegate.makeWindow(welcome: true)
        let editor = delegate.makeWindow(welcome: false)
        try checkBackdrop(welcome, material: .hudWindow)
        try checkBackdrop(editor, material: .sidebar)
        try require(welcome.contentMinSize == NSSize(width: 680, height: 410), "Welcome window resize limits")
        try require(!editor.isMovableByWindowBackground, "The editor must not compete with window dragging")
        try require(!welcome.isVisible && !editor.isVisible, "Verification windows stay offscreen")
        delegate.alignTrafficLights(in: editor)
        if let root = editor.contentView {
            let expected = root.convert(NSPoint(x: 0, y: root.bounds.maxY - StudioMetrics.titlebarHeight / 2), to: nil).y
            for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
                guard let button = editor.standardWindowButton(kind) else { throw Failure(reason: "Missing native traffic light") }
                let actual = button.convert(button.bounds, to: nil).midY
                try require(abs(expected - actual) < 0.75, "Traffic lights and toolbar are on the same centerline")
            }
        }
        welcome.contentView?.layoutSubtreeIfNeeded()
        print("PASS Welcome and editor use native behind-window material; offscreen windows stay hidden")
        try await checkTemplates(welcomeDelegate.model, welcome: welcome, library: templateDirectory, in: directory)

        let probe = ProbeWindow(contentRect: NSRect(x: 0, y: 0, width: 1024, height: 579),
                                styleMask: editor.styleMask, backing: .buffered, defer: false)
        probe.appearance = editor.appearance
        probe.titlebarAppearsTransparent = true
        probe.titleVisibility = .hidden
        probe.isOpaque = false
        probe.backgroundColor = .clear
        let host = editor.contentView
        editor.contentView = NSView(frame: .zero)
        probe.contentView = host
        model.window = probe
        model.openTemplate(.studio)
        try await wait("source editor mounted", in: probe) { sourceEditor(in: probe.contentView) != nil }
        guard let text = sourceEditor(in: probe.contentView), let initial = model.activeDocument?.text else {
            throw Failure(reason: "Missing native source editor")
        }
        try require(text.isEditable && text.isSelectable, "Native editor should be editable and selectable")
        let editorBounds = text.convert(text.visibleRect, to: nil)
        try require(editorBounds.width > 300 && editorBounds.height > 450, "Native editor must fill the center pane (\(editorBounds))")
        try await wait("editor received first responder", in: probe) { probe.firstResponder === text }
        let capturePoint = CGPoint(x: editorBounds.midX, y: editorBounds.midY)
        let hit = probe.contentView?.hitTest(probe.contentView?.convert(capturePoint, from: nil) ?? .zero)
        try require(hit === text || hit?.isDescendant(of: text) == true, "Source editor must receive pointer input (\(hit.map { String(describing: Swift.type(of: $0)) } ?? "none"))")
        let range = (initial as NSString).range(of: "Definitions · Examples · Practice")
        try require(range.location != NSNotFound, "Sample contains editable cover text")
        try require(text.string.utf8.elementsEqual(initial.utf8), "Editor renders the installed source")
        try await waitForInitialPaper(model, in: probe)
        text.setSelectedRange(NSRange(location: range.location + range.length, length: 0))
        try type("x", into: probe)
        try require(model.activeDocument?.text.contains("Practicex") == true, "A real NSTextView key event must reach the workspace")
        try require(probe.undoManager?.canUndo == true, "Typing must register native undo")
        try require(model.tabs.first?.isDirty == true && model.activeTabPath == model.activeDocument?.path,
                    "The tab indicator follows the first native edit")
        NSApp.sendAction(NSSelectorFromString("undo:"), to: probe, from: nil)
        try require(model.activeDocument?.text == initial && model.tabs.first?.isDirty == false,
                    "Native window undo must restore the workspace buffer and clean tab")
        NSApp.sendAction(NSSelectorFromString("redo:"), to: probe, from: nil)
        try require(model.activeDocument?.text.contains("Practicex") == true, "Native window redo must restore the typed character")
        NSApp.sendAction(NSSelectorFromString("undo:"), to: probe, from: nil)
        try await waitForInitialPaper(model, in: probe)
        guard let surface = view(ofType: PreviewSurface.self, below: probe.contentView),
              let preview = surface.front else { throw Failure(reason: "Missing native PDFKit view") }
        try require((preview.document?.page(at: 0)?.string ?? "").contains("Advanced Mathematics"), "Preview contains typeset text")
        try await checkLayoutSwitches(model, in: probe, text: text, surface: surface)
        model.preview.request(.next)
        try await wait("PDFKit moved to the next page", in: probe) { model.preview.currentPage == 2 }
        print("PASS AppKit hit testing, first responder, typing, Undo/Redo, and native PDF preview/page controls")

        try await checkPresentation(model)
        model.setPreviewFollowing(false)
        let previous = model.pdf?.id
        let original = model.activeDocument?.text ?? ""
        let end = (text.string as NSString).length
        text.insertText("\n#quillframeunknown()\n", replacementRange: NSRange(location: end, length: 0))
        try await wait("failed live compile reported", in: probe) { model.typesetStatus == .failed }
        try require(model.pdf?.id == previous && model.issueCount > 0 && !model.canExport && !model.canPresent && surface.front === preview,
                    "A source error must keep the last PDF and its visible view, show diagnostics, and disable export")
        guard let id = model.activeDocumentID else { throw Failure(reason: "Missing active document") }
        let editTime = ContinuousClock.now
        let beforeRecovery = surface.front?.viewport
        let beforeClip = surface.front?.documentView?.enclosingScrollView?.contentView.bounds
        model.edit(original + "\nLive recovery.\n", in: id)
        try await wait("current PDF repainted from a live edit", in: probe) {
            model.canExport && model.pdf?.id != previous && model.preview.displayedTicket == model.pdf?.id
        }
        try require(model.preview.currentPage == 2,
                    "Live recovery retains the page when following is off: \(String(describing: beforeRecovery)) / \(String(describing: beforeClip)) → \(String(describing: surface.front?.viewport)) / \(String(describing: surface.front?.documentView?.enclosingScrollView?.contentView.bounds)); reported \(model.preview.currentPage)")
        model.setPreviewFollowing(true)
        print("MEASURE Two-page live edit to staged preview: \(ContinuousClock.now - editTime) (includes debounce and test sampling)")
        model.setLayout(.preview)
        model.setLayout(.split)
        try await wait("split mode restored editor focus", in: probe) { probe.firstResponder === text }
        print("PASS Failed live typeset retains the previous PDF; recovery enables export again")
        try await checkMathCompletion(model, editor: text, in: probe)
        try await checkCenteredEquation(model, editor: text, in: probe)

        let input = directory.appendingPathComponent("Sample Project", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
        let main = input.appendingPathComponent("main.typ")
        let chapter = input.appendingPathComponent("chapter.typ")
        let asset = Data([0, 7, 249, 0, 10])
        try asset.write(to: input.appendingPathComponent("sample.bin"))
        try Data("private".utf8).write(to: input.appendingPathComponent(".private"))
        try "#include \"chapter.typ\"\n".write(to: main, atomically: true, encoding: .utf8)
        try "= A CJK chapter\n这里 searchable text.\n".write(to: chapter, atomically: true, encoding: .utf8)
        model.openWorkspace(input, replacingConfirmed: true)
        try await wait("multi-file project opened and compiled", in: probe) {
            model.activeDocument?.name == "main.typ" && model.files.count == 3 && model.canExport
        }
        model.showFind(project: true)
        model.searchQuery = "searchable"
        try await wait("search located an unopened file", in: probe) { model.searchGroups.first?.path.name == "chapter.typ" }
        guard let group = model.searchGroups.first, let match = group.hits.first else { throw Failure(reason: "Missing search match") }
        model.navigate(to: group.path, target: EditorJump(line: match.line, column: match.column, length: match.length))
        try await wait("search result focused and selected in source", in: probe) {
            model.activeDocument?.name == "chapter.typ" && probe.firstResponder === text &&
                (text.string as NSString).substring(with: text.selectedRange()) == "searchable"
        }
        try type("a", into: probe)
        try require(model.activeDocument?.text.contains("这里 a text.") == true, "Typing after a jump replaces the selected Unicode-aware result")
        model.saveActive()
        try await wait("saved active file", in: probe) { model.activeDocument?.isDirty == false }
        try require(try String(contentsOf: chapter, encoding: .utf8).contains("这里 a text."), "Saving writes the active buffer to disk")
        try await wait("updated included file appears in final PDF", in: probe) {
            let currentView = view(ofType: PreviewSurface.self, below: probe.contentView)?.front
            return model.canExport && model.preview.displayedTicket == model.pdf?.id &&
                (currentView?.document?.page(at: 0)?.string ?? "").contains("a text.")
        }
        print("PASS Local project, search in unopened source, focus/selection after jump, save, and live included-file preview")
        try await checkReveal(model, editor: text, in: probe)
        try await checkSourceJump(model, editor: text, in: probe)
        try await checkExports(model, main: main, savedChapter: chapter, asset: asset, to: directory, in: probe)
        try await checkNotebookPixelHandoff(model, editor: text, in: probe)
        try await checkEditorFollow(model, editor: text, in: probe)
        try await checkSaveAndReplace(model, in: probe, directory: directory)
        try await checkEditingSession(delegate, in: probe, directory: directory)
        try await checkAutoSave(in: probe, directory: directory)
        try await checkPreviewPipeline()
    }

    private static func checkLayoutSwitches(_ model: WorkspaceModel, in window: NSWindow, text: NSTextView,
                                            surface: PreviewSurface) async throws {
        let originalWidth = surface.bounds.width
        let selection = text.selectedRange(), paper = surface.front
        let undo = window.undoManager
        for _ in 0..<3 {
            model.setLayout(.preview)
            try await wait("preview-only width", in: window) { surface.bounds.width > originalWidth + 100 }
            model.setLayout(.split)
            try await wait("restored split and focus", in: window) {
                abs(surface.bounds.width - originalWidth) < 1 && window.firstResponder === text
            }
            model.setLayout(.editor)
            try await wait("wider source editor", in: window) { text.visibleRect.width > originalWidth + 100 }
            model.setLayout(.split)
            try await wait("restored editor width", in: window) { text.visibleRect.width < originalWidth + 100 }
        }
        try require(text.selectedRange() == selection && window.firstResponder === text && window.undoManager === undo &&
                    surface.front === paper && model.preview.displayedTicket == model.pdf?.id,
                    "Switching must preserve the same text, selection, undo session, native PDF and ticket")
        var literal = OpenDocument(path: try ProjectPath("literal.typ"), text: "é")
        literal.text = "e\u{301}"
        try require(literal.isDirty && !literal.matches("é"), "A normalization-only edit changes the saved bytes")
        literal.text = "é"
        try require(!literal.isDirty, "Returning to the original bytes must clear the edit indicator")
        print("PASS Editor/split/preview geometry, responder, undo and PDF continuity; byte-exact edit indicators")
    }

    private static func waitForInitialPaper(_ model: WorkspaceModel, in window: NSWindow) async throws {
        do {
            try await wait("PDFKit presented the sample", in: window) {
                model.canExport && model.pdf?.pageCount == 2 && model.preview.currentPage == 1 && model.preview.displayedTicket == model.pdf?.id
            }
        } catch {
            let surface = view(ofType: PreviewSurface.self, below: window.contentView)
            throw Failure(reason: "\(error.localizedDescription) (\(model.typesetStatus), \(model.pdf?.pageCount ?? 0) compiled pages, "
                          + "\(model.preview.currentPage) current, \(surface?.bounds ?? .zero) preview bounds, "
                          + "\(model.preview.displayedTicket != nil) displayed, \(model.diagnosticMessage ?? "no diagnostic"))")
        }
    }

    private static func checkTemplates(_ model: WorkspaceModel, welcome: NSWindow, library: URL, in directory: URL) async throws {
        let catalog = model.templateCatalog
        await catalog.loadIfNeeded()
        try await wait("welcome selects the new Chinese template", in: welcome) {
            let picker = view(ofType: NSPopUpButton.self, below: welcome.contentView)
            return catalog.canManage && (picker?.selectedItem?.representedObject as? String) == DocumentTemplate.defaultForNewDocument.id
                && picker?.itemTitles.contains(DocumentTemplate.notesOrganizer.name) == true
                && picker?.itemTitles.contains(DocumentTemplate.cucSlides.name) == true
        }

        model.openTemplate()
        try require(model.root == nil && model.activeDocument?.snapshot == nil && model.hasUnsavedChanges
                    && model.activeDocument?.text.contains("中文文档标题") == true,
                    "The default new document is an unsaved Chinese draft")
        model.closeProject()
        model.openTemplate(.blank)
        try require(model.activeDocument?.text == "" && !model.hasUnsavedChanges, "Blank remains an available clean document")
        model.closeProject()

        model.openTemplate(.notesOrganizer)
        try await wait("the notebook template produced a preview", in: welcome) {
            model.activeDocument?.name == "notes-organizer.typ" && model.canExport
        }
        try require(model.activeDocument?.snapshot == nil && model.hasUnsavedChanges,
                    "The notebook is an independent unsaved draft")
        model.closeProject()

        let original = directory.appendingPathComponent("我的文档模板.typ")
        let source = "= 我的模板\n\n这段文字会保留。\n"
        try Data(source.utf8).write(to: original)
        let templateID = try await catalog.add(from: original)
        try await wait("imported template appeared in the native picker", in: welcome) {
            view(ofType: NSPopUpButton.self, below: welcome.contentView)?.itemTitles.contains(original.lastPathComponent) == true
        }
        try require(try Data(contentsOf: original) == Data(source.utf8), "Import leaves the source untouched")

        let reopened = TemplateCatalog(directory: library)
        await reopened.loadIfNeeded()
        guard let template = reopened.templates.first(where: { $0.id == templateID.uuidString }) else {
            throw Failure(reason: "Template did not persist across reopening")
        }
        model.openTemplate(template)
        guard let draft = model.activeDocument else { throw Failure(reason: "No draft created from the personal template") }
        try require(draft.text == source && draft.snapshot == nil && draft.isDirty && model.root == nil,
                    "A personal template creates an independent unsaved draft")
        model.edit(source + "个人笔记。\n", in: draft.id)
        model.closeProject()
        model.openTemplate(template)
        try require(model.activeDocument?.id != draft.id && model.activeDocument?.text == source,
                    "Editing one draft leaves the next copy unchanged")
        model.closeProject()

        try await catalog.remove(templateID)
        let afterRemoval = TemplateCatalog(directory: library)
        await afterRemoval.loadIfNeeded()
        try require(afterRemoval.entries.isEmpty && (try Data(contentsOf: original)) == Data(source.utf8),
                    "Removing the stored template does not remove or edit the source")
        try await wait("removed template disappeared from the native picker", in: welcome) {
            view(ofType: NSPopUpButton.self, below: welcome.contentView)?.itemTitles.contains(original.lastPathComponent) == false
        }
        print("PASS Welcome default and both new choices, local template import/reopen/remove, and independent unsaved drafts")
    }

    private static func checkMathCompletion(_ model: WorkspaceModel, editor: NSTextView, in window: NSWindow) async throws {
        guard let document = model.activeDocument else { throw Failure(reason: "Missing source document for math completion") }
        let prefix = "= Math completion\n\n前🙂 "
        let source = prefix + "\n"
        model.edit(source, in: document.id)
        try await wait("math test buffer loaded", in: window) { editor.string == source && window.firstResponder === editor }
        let caret = NSRange(location: prefix.utf16.count, length: 0)
        editor.setSelectedRange(caret)
        editor.scrollRangeToVisible(caret)
        try type("$", keyCode: 21, modifiers: .shift, into: window)
        try require(editor.string == prefix + "$$\n" && editor.selectedRange().location == caret.location + 1,
                    "A native $ key inserts both delimiters and keeps the UTF-16 caret between them")
        let before = prefix + "$"
        let after = "$\n"
        for letter in ["f", "r", "a"] { try type(letter, into: window) }
        try await wait("native math completion for fra appeared", in: window) {
            view(ofType: NSView.self, below: window.contentView) {
                $0.accessibilityLabel() == "Typst completions" && !$0.isHiddenOrHasHiddenAncestor &&
                ($0.accessibilityValue() as? String) == "frac"
            } != nil
        }
        try type("\t", keyCode: 48, into: window)
        try require(model.activeDocument?.text == before + "frac()" + after,
                    "Tab commits the official math call without removing the dollar delimiters")
        try require(editor.selectedRange() == NSRange(location: before.utf16.count + 5, length: 0),
                    "Completion leaves the caret inside the math call")
        model.edit(document.text, in: document.id)
        print("PASS Native key events trigger official math completion; Tab replaces fra and puts the caret in frac()")
    }

    private static func checkCenteredEquation(_ model: WorkspaceModel, editor: NSTextView, in window: NSWindow) async throws {
        guard let document = model.activeDocument else { throw Failure(reason: "Missing source document for display math") }
        let prefix = "#set page(width: 240pt, height: 140pt, margin: 22pt)\n"
        model.edit(prefix, in: document.id)
        try await wait("display math test buffer loaded", in: window) { editor.string == prefix && window.firstResponder === editor }
        let start = prefix.utf16.count
        editor.setSelectedRange(NSRange(location: start, length: 0))
        try type("¥", keyCode: 21, modifiers: .shift, into: window)
        try type(" ", keyCode: 49, into: window)
        try require(editor.string == prefix + "$  $" && editor.selectedRange() == NSRange(location: start + 2, length: 0),
                    "A native Space key adds both display-math spaces and keeps the caret between them")
        try type("（", keyCode: 25, modifiers: .shift, into: window)
        try type("x", keyCode: 7, into: window)
        try type("＋", keyCode: 24, modifiers: .shift, into: window)
        try type("1", keyCode: 18, into: window)
        try type("）", keyCode: 29, modifiers: .shift, into: window)
        try type("￥", keyCode: 21, modifiers: .shift, into: window)
        try require(model.activeDocument?.text == prefix + "$ (x+1) $" && editor.selectedRange().location == start + 9,
                    "Full-width punctuation and a closing yen key produce one balanced display equation")
        let surface = view(ofType: PreviewSurface.self, below: window.contentView)
        try await wait("display equation painted by Typst", in: window) {
            model.canExport && model.pdf?.pageCount == 1 && model.preview.displayedTicket == model.pdf?.id
        }
        guard let page = surface?.front?.document?.page(at: 0), let text = page.string, !text.isEmpty,
              let equation = page.selection(for: NSRange(location: 0, length: text.utf16.count)) else {
            throw Failure(reason: "Missing equation in the compiled PDF")
        }
        let bounds = equation.bounds(for: page)
        try require(!bounds.isEmpty && abs(bounds.midX - page.bounds(for: .mediaBox).midX) < 4,
                    "The equation produced by the keyboard shortcut must render at the center of the page (\(bounds))")
        model.edit(document.text, in: document.id)
        print("PASS Shift+4 (¥/￥), Space, full-width punctuation and native pairs produce a centered Typst equation in the PDF")
    }

    private static func checkReveal(_ model: WorkspaceModel, editor: NSTextView, in window: NSWindow) async throws {
        guard let canvas = view(ofType: PreviewSurface.self, below: window.contentView)?.front,
              let page = canvas.document?.page(at: 0), let stale = page.selection(for: NSRange(location: 0, length: 3)) else {
            throw Failure(reason: "Missing PDF text selection in fixture")
        }
        let end = (editor.string as NSString).range(of: "a text.")
        try require(end.location != NSNotFound, "Expected edited source before sync")
        editor.setSelectedRange(NSRange(location: end.location + end.length, length: 0))
        try await wait("source caret reached end of the CJK line", in: window) {
            model.selection.line == 2 && model.selection.column > 9
        }
        canvas.currentSelection = stale
        model.synchronizeToPreview()
        try await wait("explicit source-to-PDF reveal cleared the previous text selection", in: window) {
            canvas.currentSelection == nil
        }
        print("PASS Explicit source-to-PDF reveal from an included CJK file clears stale PDFKit selection")
    }

    private static func checkEditorFollow(_ model: WorkspaceModel, editor: NSTextView, in window: NSWindow) async throws {
        model.closeProject()
        model.openTemplate(.notesOrganizer)
        try await wait("note template opened in the source editor", in: window) {
            model.activeDocument?.name == "notes-organizer.typ" && editor.string.contains("开始写笔记")
        }
        guard let source = model.activeDocument?.text,
              let surface = view(ofType: PreviewSurface.self, below: window.contentView) else {
            throw Failure(reason: "Missing note template workbench")
        }
        let additions = (1...16).map { index in
            "\n= 记录 \(index)\n\n/ 结果: 第 \(index) 条笔记的实际观察。\n/ 下一步: 写下还有哪些需要核对。\n"
        }.joined()
        editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
        editor.insertText(additions, replacementRange: editor.selectedRange())
        let blank = EditorPosition(line: (source + additions).components(separatedBy: "\n").count, column: 1)
        try await wait("note edit is typeset with the caret at the trailing blank line", in: window) {
            model.selection == blank && model.activeDocument?.text == source + additions &&
                model.canExport && model.preview.displayedTicket == model.pdf?.id && model.preview.pageCount > 1
        }
        let blankTarget = try await caretLocation(in: model)
        try require(Int(blankTarget.page) == model.preview.pageCount, "The trailing blank line maps to the end of the notebook")
        try await wait("preview follows the trailing blank line to the end of the notebook", in: window) {
            visible(blankTarget, in: surface.front)
        }
        let beginning = (editor.string as NSString).range(of: "把摘录写成自己的话")
        let last = (editor.string as NSString).range(of: "第 16 条笔记的实际观察")
        try require(beginning.location != NSNotFound && last.location != NSNotFound, "Find both Chinese source targets")

        model.preview.request(.zoomIn)
        model.preview.request(.zoomIn)
        model.preview.request(.page(1))
        guard let scale = surface.front?.scaleFactor else { throw Failure(reason: "Missing manual zoom") }
        editor.setSelectedRange(NSRange(location: last.location + 3, length: 0))
        try await wait("the editor reports a new caret position", in: window) { model.selection != blank }
        guard let current = model.pdf else { throw Failure(reason: "Missing current note preview") }
        let position = model.selection
        let target = try await caretLocation(in: model)
        try await wait("moving the caret follows the already typeset CJK glyph", in: window) {
            visible(target, in: surface.front)
        }
        try require(abs((surface.front?.scaleFactor ?? 0) - scale) < 0.001, "Auto-follow does not change manual zoom")

        // A new edit schedules a follow after typesetting. A later reader action
        // must win even if it happens while the new source is still compiling.
        try type("x", into: window)
        // Let the source publish if needed, but perform the PDF action before
        // the editor's queued selection callback can be delivered.
        model.preview.request(.page(1))
        try await wait("edit finishes without displacing a later manual page jump", in: window) {
            model.selection != position && model.canExport && model.pdf?.id != current.id && model.preview.displayedTicket == model.pdf?.id
        }
        try require(model.preview.currentPage == 1 && abs((surface.front?.scaleFactor ?? 0) - scale) < 0.001,
                    "A manual page jump after an edit keeps priority, with the same zoom (page \(model.preview.currentPage))")

        model.setPreviewFollowing(false)
        editor.setSelectedRange(NSRange(location: beginning.location, length: 0))
        try await wait("editor selection changed while follow is off", in: window) { model.selection.line < position.line }
        model.preview.request(.page(model.preview.pageCount))
        let before = model.pdf?.id
        try type("y", into: window)
        try await wait("edit finishes with follow disabled", in: window) {
            model.canExport && model.pdf?.id != before && model.preview.displayedTicket == model.pdf?.id
        }
        try require(model.preview.currentPage == model.preview.pageCount && abs((surface.front?.scaleFactor ?? 0) - scale) < 0.001,
                    "Disabling follow lets the user read another page while editing")
        let beginningTarget = try await caretLocation(in: model)
        model.setPreviewFollowing(true)
        try await wait("enabling follow reveals the editor again", in: window) { visible(beginningTarget, in: surface.front) }
        try require(!window.isVisible && window.firstResponder === editor, "Following preserves source focus and stays offscreen")
        print("PASS Notebook: after live edit and caret moves, actual rendered CJK location follows; manual navigation and disabled follow preserve zoom")
    }

    private static func caretLocation(in model: WorkspaceModel) async throws -> PreviewLocation {
        guard let document = model.activeDocument, let ticket = model.pdf?.id else {
            throw Failure(reason: "Missing current typeset source")
        }
        let position = model.selection
        let anchor = SourceCoordinates.previewAnchor(line: position.line, column: position.column, in: document.text)
        guard let target = try await model.compiler.reveal(path: document.path.relativePath, line: anchor.line,
                                                           column: anchor.column, for: ticket) else {
            throw Failure(reason: "Cannot locate the rendered caret at \(position) (anchor \(anchor))")
        }
        return target
    }

    private static func visible(_ target: PreviewLocation, in canvas: PreviewPDFView?) -> Bool {
        guard let canvas, target.page > 0, let page = canvas.document?.page(at: Int(target.page) - 1) else { return false }
        let box = page.bounds(for: .mediaBox)
        let glyph = canvas.convert(CGPoint(x: box.minX + target.x, y: box.maxY - target.y), from: page)
        return canvas.visiblePaperRect.contains(glyph)
    }

    private static func checkExports(_ model: WorkspaceModel, main: URL, savedChapter: URL,
                                     asset: Data, to directory: URL, in window: NSWindow) async throws {
        guard let chapter = model.activeDocument else { throw Failure(reason: "Missing included document for export") }
        let revision = chapter.text + "Unsaved for export.\n"
        model.edit(revision, in: chapter.id)
        let all = model.projectExportPayload()
        let folder = directory.appendingPathComponent("Project Export", isDirectory: true)
        let zip = directory.appendingPathComponent("Project.zip")
        try all.write(to: folder, asZIP: false)
        try all.write(to: zip, asZIP: true)
        try require(try String(contentsOf: folder.appendingPathComponent("chapter.typ"), encoding: .utf8) == revision,
                    "Both destinations use the captured unsaved buffer")
        try require(try Data(contentsOf: folder.appendingPathComponent("sample.bin")) == asset,
                    "A deliberately opened folder exports binary assets")
        try require(!FileManager.default.fileExists(atPath: folder.appendingPathComponent(".private").path),
                    "Ignore hidden files")
        try require(try Data(contentsOf: zip).starts(with: [0x50, 0x4b, 0x03, 0x04]), "ZIP has a real local file header")
        try require(try String(contentsOf: savedChapter, encoding: .utf8) == chapter.text, "Export must not save to the original")
        model.openWorkspace(main, replacingConfirmed: true)
        try await wait("same main file opened as a standalone selection", in: window) {
            model.activeDocument?.name == "main.typ" && !model.exportsWholeProject
        }
        let selected = model.projectExportPayload()
        let standalone = directory.appendingPathComponent("Only the chosen file", isDirectory: true)
        try selected.write(to: standalone, asZIP: false)
        try require(try FileManager.default.contentsOfDirectory(atPath: standalone.path) == ["main.typ"],
                    "Opening one file cannot export its entire parent directory")
        print("PASS Folder and ZIP exports preserve unsaved buffers and binary assets without copying unrelated or hidden files")
    }

    private static func checkBackdrop(_ window: NSWindow, material: NSVisualEffectView.Material) throws {
        guard let root = window.contentView,
              let backdrop = root.subviews.first as? NSVisualEffectView,
              root.subviews.count == 2, backdrop.subviews.isEmpty else {
            throw Failure(reason: "Missing independent native visual effect background")
        }
        try require(!window.isOpaque && window.backgroundColor.alphaComponent == 0,
                    "AppKit window must not occlude the behind-window compositor")
        try require(backdrop.material == material && backdrop.blendingMode == .behindWindow && backdrop.state == .active,
                    "Window must use active macOS behind-window material")
    }

    static func require(_ assertion: @autoclosure () throws -> Bool, _ label: String) throws {
        if try !assertion() { throw Failure(reason: label) }
    }

    private static func sourceEditor(in root: NSView?) -> NSTextView? {
        let view = view(ofType: NSTextView.self, below: root, matching: { $0.accessibilityLabel() == "Typst source editor" })
        return view
    }

    static func view<T: NSView>(ofType: T.Type, below root: NSView?, matching: (T) -> Bool = { _ in true }) -> T? {
        guard let root else { return nil }
        if let candidate = root as? T, matching(candidate) { return candidate }
        for child in root.subviews {
            if let candidate = view(ofType: T.self, below: child, matching: matching) { return candidate }
        }
        return nil
    }

    static func type(_ character: String, keyCode: UInt16 = 0, modifiers: NSEvent.ModifierFlags = [], into window: NSWindow) throws {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                          windowNumber: window.windowNumber, context: nil, characters: character,
                                          charactersIgnoringModifiers: character, isARepeat: false, keyCode: keyCode) else {
            throw Failure(reason: "Couldn’t construct native key event")
        }
        let undo = window.undoManager
        undo?.beginUndoGrouping()
        window.firstResponder?.keyDown(with: event)
        undo?.endUndoGrouping()
    }

    static func wait(_ label: String, in window: NSWindow, until condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(8)
        repeat {
            window.contentView?.layoutSubtreeIfNeeded()
            if condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < end
        throw Failure(reason: "Timed out: \(label)")
    }
}
