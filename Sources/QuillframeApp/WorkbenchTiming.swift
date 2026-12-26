import AppKit
import QuartzCore

/// Release-mode comparisons, opt-in only. Use fresh processes and disposable
/// data. These times include AppKit layout, not WindowServer presentation.
@MainActor
extension WorkbenchVerification {
    static func measure(started: TimeInterval) async {
        do {
            try await measureWorkbench(started: started)
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Measurement failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func measureWorkbench(started: TimeInterval) async throws {
        var fixtureTime = 0.0
        func now() -> Double { (ProcessInfo.processInfo.systemUptime - started) * 1000 - fixtureTime }
        func report(_ key: String, _ value: Double) { print("METRIC \(key) \(String(format: "%.3f", value)) ms") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Quillframe-timing-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let direct = CommandLine.arguments.contains("--direct")
        let entry = directory.appendingPathComponent("Project/main.typ")
        let fixtureStart = now()
        if direct, case let .text(_, source) = DocumentTemplate.studio.content {
            let folder = entry.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data(source.utf8).write(to: entry)
            for i in 1...1000 { try Data().write(to: folder.appendingPathComponent("asset-\(i).txt")) }
        }
        fixtureTime = now() - fixtureStart
        let preferences = StudioPreferences(defaults: nil)
        let delegate = StudioAppDelegate(started: started, preferences: preferences,
            templateDirectory: directory.appendingPathComponent("Templates"), acceptsExternalDocuments: false)
        let model = delegate.model
        report("bootstrap", now())
        delegate.prepareLaunch()
        report("withMenus", now())
        var welcome: NSWindow?
        if !direct {
            let startWindow = delegate.makeWindow(welcome: true)
            welcome = startWindow
            report("welcomeCreated", now())
            startWindow.contentView?.layoutSubtreeIfNeeded()
            startWindow.displayIfNeeded()
            CATransaction.flush()
            report("welcomeLayout", now())
            try require(!startWindow.isVisible && view(ofType: NSPopUpButton.self, below: startWindow.contentView) != nil,
                        "Offscreen welcome did not lay out its template picker")
            if !CommandLine.arguments.contains("--immediate") { try await Task.sleep(for: .milliseconds(550)) }
        }
        defer { withExtendedLifetime(welcome) {} }
        let open = direct ? 0 : now()
        if direct {
            model.openWorkspace(entry)
            while model.loadingProject && now() - open < 6_000 { try await Task.sleep(for: .milliseconds(2)) }
            try require(model.activeDocument?.name == "main.typ", "Failed to install the entry snapshot")
        } else {
            model.openTemplate(.studio)
        }
        let original = delegate.makeWindow(welcome: false)
        report("openToHost", now() - open)
        let window = ProbeWindow(contentRect: NSRect(x: 0, y: 0, width: 1140, height: 650),
                                 styleMask: original.styleMask, backing: .buffered, defer: false)
        let content = original.contentView
        original.contentView = NSView(frame: .zero)
        window.contentView = content
        window.appearance = original.appearance
        model.window = window
        model.focusEditor()
        func flush() {
            content?.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
        }
        func waitFor(_ label: String, _ ready: () -> Bool) async throws {
            let start = now()
            repeat {
                flush()
                if ready() { return }
                try await Task.sleep(for: .milliseconds(2))
            } while now() - start < 6_000
            throw Failure(reason: "Timed out measuring \(label): \(model.layout), \(model.typesetStatus), "
                          + "ticket current \(model.preview.displayedTicket == model.pdf?.id)")
        }
        flush()
        report("openToLayout", now() - open)
        try await waitFor("first responder") { window.firstResponder is NSTextView }
        report("openToEditor", now() - open)
        guard let text = window.firstResponder as? NSTextView, let surface = view(ofType: PreviewSurface.self, below: content) else {
            throw Failure(reason: "Missing editor or preview")
        }
        func displayed() -> Bool { model.canExport && surface.displayedTicket == model.pdf?.id && surface.front != nil }
        try await waitFor("initial preview", displayed)
        report("openToPDF", now() - open)
        try require(model.pdf?.pageCount == 2 && !window.isVisible, "Missing two-page offscreen fixture")
        if direct {
            try await waitFor("project listing") { model.files.count == 1001 }
            report("openToFilesAndPDF", now() - open)
            model.closeProject()
            return
        }
        model.setPreviewFollowing(false)
        let range = (text.string as NSString).range(of: "Practice")
        try require(range.location != NSNotFound, "Missing sample text")
        func series(_ name: String, _ count: Int, action: (Int) -> Void) async {
            var times: [Double] = []
            for index in 0..<count {
                let start = now()
                action(index)
                // Include batched selection, SwiftUI invalidation and native layout.
                await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                    DispatchQueue.main.async { done.resume() }
                }
                flush()
                times.append(now() - start)
                try? await Task.sleep(for: .milliseconds(12))
            }
            times.sort()
            report(name + "Median", times[count / 2])
            report(name + "P95", times[Int(ceil(Double(count) * 0.95)) - 1])
        }
        await series("caret", 40) { i in
            text.setSelectedRange(NSRange(location: range.location + i % range.length, length: 0))
        }
        await series("typing", 40) { i in
            text.insertText("x", replacementRange: NSRange(location: NSMaxRange(range) + i, length: 0))
        }
        try await waitFor("typing preview", displayed)
        await series("layout", 24) { i in model.setLayout([.editor, .split, .preview, .split][i % 4]) }
        try await waitFor("focus after switching") { window.firstResponder === text }
        try await waitFor("current paper after switching", displayed)
        var delays: [Double] = []
        for _ in 0..<9 {
            let previous = surface.displayedTicket
            let start = now()
            text.insertText("a", replacementRange: NSRange(location: NSMaxRange(range), length: 1))
            try await waitFor("live preview") { displayed() && surface.displayedTicket != previous }
            delays.append(now() - start)
            text.insertText("x", replacementRange: NSRange(location: NSMaxRange(range), length: 1))
            try await waitFor("restoration", displayed)
        }
        report("livePDFMedian", delays.sorted()[delays.count / 2])
        try require(model.activeDocument?.text == text.string && model.hasUnsavedChanges && !window.isVisible,
                    "The measurement must exercise real edits without ordering a window")
        model.closeProject()
    }
}
