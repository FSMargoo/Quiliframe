import AppKit
import Darwin
import PDFKit
import QuillframeEditor

@MainActor
extension WorkbenchVerification {
    /// Exercise the real debounce, compiler, staging and responder chain. Waiting
    /// for each handoff is intentional: a burst coalesced to one PDF misses leaks.
    static func checkEditingSession(_ delegate: StudioAppDelegate, in window: ProbeWindow, directory: URL) async throws {
        let model = delegate.model
        let url = directory.appendingPathComponent("Live editing.typ")
        let prefix = "= 编辑测试\n\n"
        let body = "\n\n" + String(repeating: "A short paragraph about a worksheet and its solution.\n\n", count: 190)
        let initial = prefix + "Start" + body
        try initial.write(to: url, atomically: true, encoding: .utf8)
        model.closeProject()
        model.searchQuery = ""
        model.setLayout(.split)
        model.openWorkspace(url, replacingConfirmed: true)
        func ready() -> Bool {
            model.canExport && model.preview.displayedTicket == model.pdf?.id
        }
        try await wait("multi-page typing fixture opened", in: window) {
            ready() && model.wordCount > 1_700 && !model.outline.isEmpty && model.preview.pageCount > 1 &&
                (window.firstResponder as? NSTextView)?.string == initial
        }
        guard let editor = window.firstResponder as? NSTextView,
              let surface = view(ofType: PreviewSurface.self, below: window.contentView) else {
            throw Failure(reason: "Missing live editor or PDF")
        }
        let rounds = min(3_000, max(12, Int(ProcessInfo.processInfo.environment["QUILLFRAME_VERIFY_EDITS"] ?? "") ?? 12))
        let baseline = try resources()
        var peak = baseline
        var expected = initial
        var changes = 0
        func awaitPaper() async throws {
            let old = surface.front
            try await wait("distinct preview after edit \(changes + 1)", in: window) { ready() && surface.front !== old }
            changes += 1
            try require(window.firstResponder === editor && old?.document == nil && old?.preparedPaper == nil,
                        "Paper handoff leaves the editor focused and releases the previous document and pixels")
            let now = try resources()
            peak.threads = max(peak.threads, now.threads)
            peak.mib = max(peak.mib, now.mib)
            try require(now.threads < baseline.threads + 40 && now.mib < baseline.mib + 384,
                        "Unbounded preview work at update \(changes): \(baseline) → \(now)")
        }
        for i in 1...rounds {
            let range = NSRange(location: prefix.utf16.count, length: expected.utf16.count - prefix.utf16.count - body.utf16.count)
            let text = "中文输入 \(i)"
            if i == 1 || i % 10 == 0 || i == rounds {
                editor.setSelectedRange(range)
                editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: range)
                try await awaitPaper()
                let marked = editor.markedRange()
                try require(editor.hasMarkedText() && marked == NSRange(location: range.location, length: 5),
                            "A preview swap preserves AppKit composition")
                let rect = editor.firstRect(forCharacterRange: marked, actualRange: nil)
                try require(rect.height > 0 && editor.convert(window.convertFromScreen(rect), from: nil).intersects(editor.visibleRect),
                            "The input method has a visible candidate anchor: \(rect)")
                editor.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            } else {
                editor.insertText(text, replacementRange: range)
            }
            expected = prefix + text + body
            try await awaitPaper()
            try require(!editor.hasMarkedText() && editor.string == expected && model.activeDocument?.text == expected,
                        "The committed CJK text reaches the correct buffer exactly once")
        }
        print("MEASURE \(changes) distinct live PDF updates, initial \(baseline), sampled peak \(peak), final \(try resources())")
        guard let paper = surface.front, let page = paper.document?.page(at: 0), let selection = page.selection(for: NSRange(location: 0, length: 2)) else {
            throw Failure(reason: "Missing selectable PDF text after live editing")
        }
        paper.setCurrentSelection(selection, animate: false)
        try require(paper.currentSelection?.string == selection.string && !paper.visiblePages.isEmpty,
                    "Read-only previews still support native selection and visible pages")

        // Follow Save immediately with the editor's red-button delegate path.
        window.isReleasedWhenClosed = false
        var hidSavedEditor: Bool?
        window.onOrderOut = {
            if hidSavedEditor == nil {
                hidSavedEditor = model.hasDocuments && !model.needsClosePermission && !model.presentsWelcome
            }
        }
        defer { window.onOrderOut = nil }
        model.saveActive()
        try require(!delegate.windowShouldClose(window) && model.hasDocuments && hidSavedEditor == nil,
                    "Closing waits for the pending save before hiding the document")
        try await wait("saved project closed", in: window) { model.presentsWelcome && !model.hasDocuments }
        try require(hidSavedEditor == true, "The saved editor is hidden before the transition to Welcome")
        try require(try Data(contentsOf: url) == Data(expected.utf8), "The complete last edit was on disk before close")
        try require(model.outline.isEmpty && model.wordCount == 0 && model.selection == EditorPosition(line: 1, column: 1) &&
                    model.jump == nil && model.editorFocusRequest == nil && model.preview.pageCount == 0 &&
                    model.pdf == nil && surface.front == nil && paper.document == nil && model.typesetStatus == .idle,
                    "Closing clears document-specific UI and preview state")
        model.openWorkspace(url, replacingConfirmed: true)
        try await wait("reopen saved text, focus and preview", in: window) {
            ready() && !model.hasUnsavedChanges && !model.presentsWelcome && model.wordCount > 1_700 &&
                (window.firstResponder as? NSTextView)?.string == expected
        }
        try require(delegate.windowShouldClose(window), "A clean project closes immediately")
        print("PASS CJK marked input, candidate anchor, native PDF selection, save during close, exact disk contents and reopen")
    }

    private static func resources() throws -> (threads: Int, mib: Int) {
        var task = proc_taskinfo()
        let size = Int32(MemoryLayout.size(ofValue: task))
        var vm = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: vm) / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS, proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &task, size) == size else {
            throw Failure(reason: "Could not measure the workbench process")
        }
        return (Int(task.pti_threadnum), Int(vm.phys_footprint / 1_048_576))
    }
}
