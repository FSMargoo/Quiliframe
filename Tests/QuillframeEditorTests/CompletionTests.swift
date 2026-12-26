import AppKit
import Testing
@testable import QuillframeEditor

@MainActor
struct CompletionTests {
    @Test
    func typingHashALShowsNativePopupAndTabCommitsWithUndo() async throws {
        let (window, surface) = editor()
        var bound = ""
        surface.onEdit = { bound = $0 }
        type("#", key: 20, in: window)
        type("a", key: 0, in: window)
        type("l", key: 37, in: window)
        let panel = surface.completions.panel
        #expect(bound == "#al")
        #expect(!panel.isHidden)
        #expect(panel.items.map(\.label) == ["align"])
        #expect(window.firstResponder === surface.textView)
        #expect(window.childWindows?.isEmpty != false)
        #expect(surface.visibleRect.contains(panel.frame))
        let screenCaret = surface.textView.firstRect(forCharacterRange: surface.textView.selectedRange(), actualRange: nil)
        let caret = surface.convert(window.convertFromScreen(screenCaret), from: nil)
        #expect(panel.frame.minY >= caret.maxY)

        // Capture the editor, not the floating view alone, to test actual compositing.
        let bitmap = try #require(surface.bitmapImageRepForCachingDisplay(in: panel.frame))
        surface.cacheDisplay(in: panel.frame, to: bitmap)
        var lightPixels = 0
        for y in 0..<bitmap.pixelsHigh {
            for x in 0..<bitmap.pixelsWide {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.9, min(color.redComponent, color.greenComponent, color.blueComponent) > 0.65 else { continue }
                lightPixels += 1
            }
        }
        #expect(lightPixels > 25, "The suggested name visibly draws in the editor pane")

        let undo = try #require(surface.textView.undoManager)
        // Synthetic events are sent in a single turn; let AppKit close the typing event group first.
        try await waitFor { undo.groupingLevel == 0 }
        type("\t", key: 48, in: window)
        #expect(bound == "#align")
        #expect(surface.textView.selectedRange() == NSRange(location: 6, length: 0))
        #expect(panel.isHidden)
        #expect(window.firstResponder === surface.textView)
        try await waitFor { undo.groupingLevel == 0 }
        #expect(NSApp.sendAction(NSSelectorFromString("undo:"), to: window, from: nil))
        #expect(bound == "#al")
        #expect(panel.isHidden)
        #expect(NSApp.sendAction(NSSelectorFromString("redo:"), to: window, from: nil))
        #expect(bound == "#align")
    }

    @Test
    func bindingsAndNavigationDismissWithoutDisturbingNativeEditing() {
        let source = "// #let alphabet = 1\n#let albatross = 2\n#"
        let (window, surface) = editor(source: source)
        type("a", key: 0, in: window)
        type("l", key: 37, in: window)
        let panel = surface.completions.panel
        #expect(panel.items.map(\.label) == ["albatross", "align"])
        type("\u{f701}", key: 125, in: window) // Down
        #expect(panel.selection == 1)
        type("\u{f700}", key: 126, in: window) // Up
        #expect(panel.selection == 0)
        type("\u{1b}", key: 53, in: window)
        #expect(panel.isHidden)
        #expect(surface.textView.string == source + "al")

        type("i", key: 34, in: window)
        #expect(panel.items.map(\.label) == ["align"])
        _ = window.makeFirstResponder(window)
        #expect(panel.isHidden)
        _ = window.makeFirstResponder(surface.textView)
        type("g", key: 5, in: window)
        #expect(!panel.isHidden)
        surface.textView.setSelectedRange(NSRange(location: 0, length: 1))
        #expect(panel.isHidden)
    }

    @Test
    func noPopupInBodyCommentsEscapesOrMarkedText() {
        for prefix in ["Body ", "// ", "/* comment\n", "\\", "`", "#text(\""] {
            let (window, surface) = editor(source: prefix)
            if prefix != "Body " { type("#", key: 20, in: window) }
            type("a", key: 0, in: window)
            type("l", key: 37, in: window)
            #expect(surface.completions.panel.isHidden, "Unexpected popup for \(prefix)")
        }
        let (window, surface) = editor(source: "#")
        type("a", key: 0, in: window)
        type("l", key: 37, in: window)
        #expect(!surface.completions.panel.isHidden)
        surface.textView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                                      replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(surface.textView.hasMarkedText())
        #expect(surface.completions.panel.isHidden)
        surface.textView.unmarkText()
        #expect(surface.completions.panel.isHidden)
        surface.update(documentID: UUID(), source: "#al", jump: nil, fontSize: 11, wrapsLines: true, fontName: nil, diagnostics: [])
        #expect(surface.completions.panel.isHidden, "Document switching is not typing")
    }

    @Test
    func asyncProviderUsesExactSnapshotAndSnippetPlacement() async throws {
        let (window, surface) = editor(source: "🙂\n#")
        let recorder = ProviderRecorder()
        surface.completions.provider = { request in
            await recorder.add(request)
            return [
                EditorCompletion(label: "invalid", replacementRange: NSRange(location: 1, length: request.utf8Offset)),
                EditorCompletion(label: "align", insertionText: "align(center)", detail: "Layout",
                                 replacementRange: NSRange(location: 4, length: 2), selection: NSRange(location: 6, length: 6)),
            ]
        }
        type("a", key: 0, in: window)
        type("l", key: 37, in: window)
        #expect(surface.completions.panel.isHidden, "Do not offer a guessed insertion while the engine is available")
        try await waitFor { !surface.completions.panel.isHidden }
        let requests = await recorder.requests
        #expect(requests.count == 1)
        let request = try #require(requests.last)
        #expect(request.source == "🙂\n#al")
        #expect(request.position == EditorPosition(line: 2, column: 4))
        #expect(request.utf8Offset == 8)
        #expect(request.prefix == "al")
        #expect(!request.explicit)
        #expect(surface.completions.panel.items.map(\.label) == ["align"])
        type("\r", key: 36, in: window)
        #expect(surface.textView.string == "🙂\n#align(center)")
        #expect(surface.textView.selectedRange() == NSRange(location: 10, length: 6))
    }

    @Test
    func providerIsQueriedForFieldsArgumentsAndImportsNotPlainMarkup() async throws {
        for (prefix, character) in [("#text", "."), ("#text(lang", ":"), ("#import ", "\""), ("Body ", "#")] {
            let (window, surface) = editor(source: prefix)
            let recorder = ProviderRecorder()
            surface.completions.provider = { request in
                await recorder.add(request)
                return [EditorCompletion(label: "from engine")]
            }
            type(character, key: 0, in: window)
            try await waitFor { !surface.completions.panel.isHidden }
            let recorded = await recorder.requests
            let request = try #require(recorded.first)
            let beforeCaret = prefix + character
            // The import path is now a paired string; completion gets both quotes.
            #expect(request.source == beforeCaret + (character == "\"" ? "\"" : ""))
            #expect(request.utf8Offset == beforeCaret.utf8.count)
        }
    }

    @Test
    func typingMathFractionBeforeClosingDelimiterCommitsAndUndoesOnlyCompletion() async throws {
        let (window, surface) = editor()
        type("$", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.string == "$$")
        #expect(surface.textView.selectedRange() == NSRange(location: 1, length: 0))
        type("f", key: 3, in: window)
        type("r", key: 15, in: window)
        type("a", key: 0, in: window)
        #expect(surface.textView.string == "$fra$")
        #expect(surface.textView.selectedRange() == NSRange(location: 4, length: 0))
        #expect(!surface.completions.panel.isHidden)
        #expect(surface.completions.panel.items.map(\.label) == ["frac", "frak"])
        #expect(window.firstResponder === surface.textView)

        let undo = try #require(surface.textView.undoManager)
        try await waitFor { undo.groupingLevel == 0 }
        type("\t", key: 48, in: window)
        #expect(surface.textView.string == "$frac$")
        #expect(surface.textView.selectedRange() == NSRange(location: 5, length: 0))
        try await waitFor { undo.groupingLevel == 0 }
        #expect(NSApp.sendAction(NSSelectorFromString("undo:"), to: window, from: nil))
        #expect(surface.textView.string == "$fra$")
        #expect(surface.completions.panel.isHidden)
    }

    @Test
    func mathProviderCommitsSnippetBetweenAutomaticallyPairedDollars() async throws {
        let (window, surface) = editor(source: "前🙂 ")
        let recorder = ProviderRecorder()
        surface.completions.provider = { request in
            await recorder.add(request)
            return [EditorCompletion(label: "frac", insertionText: "frac()", selection: NSRange(location: 5, length: 0))]
        }
        type("$", key: 21, modifiers: .shift, in: window)
        type("f", key: 3, in: window)
        type("r", key: 15, in: window)
        type("a", key: 0, in: window)
        try await waitFor { !surface.completions.panel.isHidden }
        let requests = await recorder.requests
        let request = try #require(requests.last)
        #expect(request.source == "前🙂 $fra$")
        #expect(request.prefix == "fra")
        #expect(request.utf8Offset == "前🙂 $fra".utf8.count)
        type("\t", key: 48, in: window)
        #expect(surface.textView.string == "前🙂 $frac()$")
        #expect(surface.textView.selectedRange() == NSRange(location: "前🙂 $frac(".utf16.count, length: 0))
        type(")", key: 29, modifiers: .shift, in: window)
        type("$", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.string == "前🙂 $frac()$")
        #expect(surface.textView.selectedRange() == NSRange(location: "前🙂 $frac()$".utf16.count, length: 0))
    }

    @Test
    func automaticMathProviderReceivesArgumentsFieldsEscapesAndMultilineAtoms() async throws {
        let cases: [(before: String, after: String, key: String, code: UInt16, prefix: String)] = [
            ("$fr", "$", "a", 0, "fra"),
            ("$ x_fr", " $", "a", 0, "fra"),
            ("标题🙂\n$\n2sq", "\n$", "r", 15, "sqr"),
            ("$ arrow", " $", ".", 47, ""),
            ("$ arrow.", " $", "r", 15, "r"),
            ("$ frac(1, ", ") $", "a", 0, "a"),
            ("$ #text(si", ") $", "z", 6, "siz"),
            ("$ #a", "$", "l", 37, "al"),
        ]
        for sample in cases {
            let (window, surface) = editor(source: sample.before + sample.after)
            surface.textView.setSelectedRange(NSRange(location: sample.before.utf16.count, length: 0))
            let recorder = ProviderRecorder()
            surface.completions.provider = { request in
                await recorder.add(request)
                return [EditorCompletion(label: "from equation provider")]
            }
            type(sample.key, key: sample.code, in: window)
            try await waitFor { !surface.completions.panel.isHidden }
            let requests = await recorder.requests
            let request = try #require(requests.first)
            #expect(requests.count == 1)
            #expect(request.source == sample.before + sample.key + sample.after)
            #expect(request.utf8Offset == (sample.before + sample.key).utf8.count)
            #expect(request.prefix == sample.prefix)
            #expect(!request.explicit)
            #expect(window.firstResponder === surface.textView)
        }
    }

    @Test
    func equationsDoNotLeakCompletionIntoMarkupLiteralsOrComposition() {
        for literal in ["Body ", "$x$ ", "\\$", "// $", "/* display $\n", "`$", "$ \"", "$ // "] {
            let (window, surface) = editor(source: literal)
            type("s", key: 1, in: window)
            type("q", key: 12, in: window)
            type("r", key: 15, in: window)
            #expect(surface.textView.string == literal + "sqr")
            #expect(surface.completions.panel.isHidden, "Unexpected math completion after \(literal)")
        }

        let (window, surface) = editor(source: "$ sq")
        type("r", key: 15, in: window)
        #expect(surface.completions.panel.items.map(\.label) == ["sqrt"])
        type("$", key: 21, modifiers: .shift, in: window)
        type("s", key: 1, in: window)
        type("q", key: 12, in: window)
        type("r", key: 15, in: window)
        #expect(surface.textView.string == "$ sqr$sqr")
        #expect(surface.completions.panel.isHidden)

        surface.textView.setSelectedRange(NSRange(location: 5, length: 0))
        type(" ", key: 49, modifiers: .control, in: window)
        #expect(!surface.completions.panel.isHidden)
        surface.textView.setMarkedText("数", selectedRange: NSRange(location: 1, length: 0),
                                       replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(surface.textView.hasMarkedText())
        #expect(surface.completions.panel.isHidden)
        surface.textView.unmarkText()
        #expect(surface.completions.panel.isHidden)
    }

    @Test
    func staleAndEmptyEngineResponsesDoNotShowFallbackButErrorsDo() async throws {
        let (window, surface) = editor(source: "#al")
        let release = ProviderGate()
        let completed = ProviderRecorder()
        surface.completions.provider = { request in
            await release.wait()
            await completed.add(request)
            return [EditorCompletion(label: "stale")]
        }
        type(" ", key: 49, modifiers: .control, in: window)
        try await waitFor { await release.started }
        type("\u{1b}", key: 53, in: window)
        await release.release()
        try await waitFor { await completed.requests.count == 1 }
        await drainMainQueue()
        #expect(surface.completions.panel.isHidden)
        #expect(surface.textView.string == "#al")
        let request = await completed.requests.first
        #expect(request?.explicit == true)

        let empty = ProviderRecorder()
        surface.completions.provider = { request in
            await empty.add(request)
            return []
        }
        type(" ", key: 49, modifiers: .control, in: window)
        try await waitFor { await empty.requests.count == 1 }
        await drainMainQueue()
        #expect(surface.completions.panel.isHidden)
        surface.completions.provider = { _ in throw CocoaError(.featureUnsupported) }
        type(" ", key: 49, modifiers: .control, in: window)
        try await waitFor { !surface.completions.panel.isHidden }
        #expect(surface.completions.panel.items.map(\.label) == ["align"])
    }

    @Test
    func popupFlipsAboveCaretAtViewportBottom() throws {
        let source = Array(repeating: "line", count: 35).joined(separator: "\n") + "\n#a"
        let (window, surface) = editor(source: source)
        type("l", key: 37, in: window)
        let panel = surface.completions.panel
        #expect(!panel.isHidden)
        #expect(surface.visibleRect.contains(panel.frame))
        let screenCaret = surface.textView.firstRect(forCharacterRange: surface.textView.selectedRange(), actualRange: nil)
        let caret = surface.convert(window.convertFromScreen(screenCaret), from: nil)
        #expect(panel.frame.maxY <= caret.minY)
    }

    private func editor(source: String = "") -> (CompletionWindow, EditorSurface) {
        _ = NSApplication.shared
        let frame = NSRect(x: 0, y: 0, width: 365, height: 225)
        let window = CompletionWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let surface = EditorSurface()
        surface.frame = frame
        surface.wantsLayer = true
        window.contentView = surface
        surface.update(documentID: UUID(), source: source, jump: nil, fontSize: 11, wrapsLines: true, fontName: nil, diagnostics: [])
        surface.layoutSubtreeIfNeeded()
        _ = window.makeFirstResponder(surface.textView)
        let end = NSRange(location: source.utf16.count, length: 0)
        surface.textView.setSelectedRange(end)
        surface.textView.scrollRangeToVisible(end)
        return (window, surface)
    }

    private func type(_ character: String, key: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: CompletionWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: character,
                                    charactersIgnoringModifiers: character, isARepeat: false, keyCode: key)!
        let undo = window.firstResponder?.undoManager
        undo?.beginUndoGrouping()
        window.firstResponder?.keyDown(with: event)
        undo?.endUndoGrouping()
    }

    private func waitFor(_ test: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            if await test() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Completion did not reach the expected state")
        throw CocoaError(.executableLoad)
    }

    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
    }
}

@MainActor
private final class CompletionWindow: NSWindow {
    override var isKeyWindow: Bool { true }
}

private actor ProviderRecorder {
    private(set) var requests: [EditorCompletionRequest] = []
    func add(_ request: EditorCompletionRequest) { requests.append(request) }
}

private actor ProviderGate {
    private var provider: CheckedContinuation<Void, Never>?
    var started: Bool { provider != nil }
    func wait() async {
        await withCheckedContinuation { provider = $0 }
    }
    func release() { provider?.resume(); provider = nil }
}
