import AppKit
import Darwin
import PDFKit
import QuillframeEditor
import QuillframeWorkspace

/// Exercises the shipped layout and AppKit responder chain without ordering a window on screen.
@MainActor
enum WorkbenchVerification {
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
    }

    private final class ProbeWindow: NSWindow {
        override var isKeyWindow: Bool { true }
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
        let preferences = StudioPreferences(defaults: nil)
        let delegate = StudioAppDelegate(started: ProcessInfo.processInfo.systemUptime, preferences: preferences)
        let model = delegate.model
        let welcome = delegate.makeWindow(welcome: true)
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
        try require(editorBounds.width > 320 && editorBounds.height > 450, "Native editor must fill the center pane (\(editorBounds))")
        try await wait("editor received first responder", in: probe) { probe.firstResponder === text }
        let capturePoint = CGPoint(x: editorBounds.midX, y: editorBounds.midY)
        let hit = probe.contentView?.hitTest(probe.contentView?.convert(capturePoint, from: nil) ?? .zero)
        try require(hit === text || hit?.isDescendant(of: text) == true, "Source editor must receive pointer input (\(hit.map { String(describing: Swift.type(of: $0)) } ?? "none"))")
        let range = (initial as NSString).range(of: "Definitions · Examples · Practice")
        try require(range.location != NSNotFound, "Sample contains editable cover text")
        try require(text.string.utf8.elementsEqual(initial.utf8), "Editor renders the installed source")
        text.setSelectedRange(NSRange(location: range.location + range.length, length: 0))
        try type("x", into: probe)
        try require(model.activeDocument?.text.contains("Practicex") == true, "A real NSTextView key event must reach the workspace")
        try require(probe.undoManager?.canUndo == true, "Typing must register native undo")
        NSApp.sendAction(NSSelectorFromString("undo:"), to: probe, from: nil)
        try require(model.activeDocument?.text == initial, "Native window undo must restore the workspace buffer")
        NSApp.sendAction(NSSelectorFromString("redo:"), to: probe, from: nil)
        try require(model.activeDocument?.text.contains("Practicex") == true, "Native window redo must restore the typed character")
        NSApp.sendAction(NSSelectorFromString("undo:"), to: probe, from: nil)
        try await wait("PDFKit presented the sample", in: probe) {
            model.canExport && model.pdf?.pageCount == 2 && model.preview.currentPage == 1 && model.preview.displayedTicket == model.pdf?.id
        }
        guard let surface = view(ofType: PreviewSurface.self, below: probe.contentView),
              let preview = surface.front else { throw Failure(reason: "Missing native PDFKit view") }
        try require((preview.document?.page(at: 0)?.string ?? "").contains("Advanced Mathematics"), "Preview contains typeset text")
        model.preview.request(.next)
        try await wait("PDFKit moved to the next page", in: probe) { model.preview.currentPage == 2 }
        print("PASS AppKit hit testing, first responder, typing, Undo/Redo, and native PDF preview/page controls")

        let previous = model.pdf?.id
        let original = model.activeDocument?.text ?? ""
        let end = (text.string as NSString).length
        text.insertText("\n#quillframeunknown()\n", replacementRange: NSRange(location: end, length: 0))
        try await wait("failed live compile reported", in: probe) { model.typesetStatus == .failed }
        try require(model.pdf?.id == previous && model.issueCount > 0 && !model.canExport && surface.front === preview,
                    "A source error must keep the last PDF and its visible view, show diagnostics, and disable export")
        guard let id = model.activeDocumentID else { throw Failure(reason: "Missing active document") }
        let editTime = ContinuousClock.now
        model.edit(original + "\nLive recovery.\n", in: id)
        try await wait("current PDF repainted from a live edit", in: probe) {
            model.canExport && model.pdf?.id != previous && model.preview.displayedTicket == model.pdf?.id
        }
        try require(model.preview.currentPage == 2, "Live recovery must not jump back to page one")
        print("MEASURE Two-page live edit to staged preview: \(ContinuousClock.now - editTime) (includes debounce and test sampling)")
        model.setLayout(.preview)
        model.setLayout(.split)
        try await wait("split mode restored editor focus", in: probe) { probe.firstResponder === text }
        print("PASS Failed live typeset retains the previous PDF; recovery enables export again")
        try await checkMathCompletion(model, editor: text, in: probe)
        try await checkCenteredEquation(model, editor: text, in: probe)

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quillframe-workbench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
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
        try require(try String(contentsOf: chapter, encoding: .utf8).contains("这里 a text."), "Saving writes the active buffer to disk")
        try await wait("updated included file appears in final PDF", in: probe) {
            let currentView = view(ofType: PreviewSurface.self, below: probe.contentView)?.front
            return model.canExport && model.preview.displayedTicket == model.pdf?.id &&
                (currentView?.document?.page(at: 0)?.string ?? "").contains("a text.")
        }
        print("PASS Local project, search in unopened source, focus/selection after jump, save, and live included-file preview")
        try await checkReveal(model, editor: text, in: probe)
        try await checkExports(model, main: main, savedChapter: chapter, asset: asset, to: directory, in: probe)
        try await checkPreviewPipeline()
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
        try type("$", keyCode: 21, modifiers: .shift, into: window)
        try type(" ", keyCode: 49, into: window)
        try require(editor.string == prefix + "$  $" && editor.selectedRange() == NSRange(location: start + 2, length: 0),
                    "A native Space key adds both display-math spaces and keeps the caret between them")
        try type("x", keyCode: 7, into: window)
        try type("$", keyCode: 21, modifiers: .shift, into: window)
        try require(model.activeDocument?.text == prefix + "$ x $" && editor.selectedRange().location == start + 5,
                    "Typing a closing dollar leaves both display-math spaces intact")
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
        print("PASS Native dollar and Space create display math, and Typst renders the equation centered in the PDF")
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

    private static func view<T: NSView>(ofType: T.Type, below root: NSView?, matching: (T) -> Bool = { _ in true }) -> T? {
        guard let root else { return nil }
        if let candidate = root as? T, matching(candidate) { return candidate }
        for child in root.subviews {
            if let candidate = view(ofType: T.self, below: child, matching: matching) { return candidate }
        }
        return nil
    }

    private static func type(_ character: String, keyCode: UInt16 = 0, modifiers: NSEvent.ModifierFlags = [], into window: NSWindow) throws {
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
