import AppKit
import Testing
@testable import QuillframeEditor

struct NativeEditorTests {
    @Test
    @MainActor
    func testNativeEditsAndUndoAreIsolatedByDocument() {
        let surface = makeSurface()
        let first = UUID()
        let second = UUID()
        var bound = ""
        surface.onEdit = { bound = $0 }
        show(first, "first", in: surface)
        let firstUndo = surface.textView.undoManager!
        insert("!", at: 5, in: surface)
        #expect(bound == "first!")
        #expect(firstUndo.canUndo)

        show(second, "second", in: surface)
        let secondUndo = surface.textView.undoManager!
        #expect(!(firstUndo === secondUndo))
        #expect(!(secondUndo.canUndo))
        insert("?", at: 6, in: surface)
        #expect(bound == "second?")
        #expect(secondUndo.canUndo)

        show(first, "first!", in: surface)
        #expect(surface.textView.selectedRange().location == 6)
        firstUndo.undo()
        #expect(bound == "first")
        #expect(surface.textView.string == "first")
        firstUndo.redo()
        #expect(surface.textView.string == "first!")

        show(second, "second?", in: surface)
        secondUndo.undo()
        #expect(surface.textView.string == "second")
    }

    @Test
    @MainActor
    func testJumpAndDiagnosticUseScalarCoordinatesAndMatchCanRepeat() {
        let surface = makeSurface()
        let document = UUID()
        let text = "= Title\n🙂key\n"
        let diagnostic = EditorDiagnostic(line: 2, column: 2, length: 3, message: "Example")
        show(document, text, jump: EditorJump(line: 2, column: 2, length: 3), diagnostics: [diagnostic], in: surface)
        let range = NSRange(location: 10, length: 3)
        #expect(surface.textView.selectedRange() == range)
        #expect(surface.layoutManager.match == range)
        #expect(surface.layoutManager.diagnostics.first?.range == range)
        #expect(surface.gutterSeverities[1] == .error)
        surface.textView.setSelectedRange(NSRange(location: 0, length: 0))
        #expect(surface.layoutManager.match == nil)
        show(document, text, jump: EditorJump(line: 2, column: 2, length: 3), diagnostics: [diagnostic], in: surface)
        #expect(surface.textView.selectedRange() == range)
        #expect(surface.layoutManager.match == range)
    }

    @Test
    @MainActor
    func testColoringMovesUnchangedSuffixAndKeepsNativeTypingAttributes() {
        let surface = makeSurface()
        let source = "plain\nfirst\nsecond\n// comment\n"
        show(UUID(), source, in: surface)
        let oldSuffix = (source as NSString).range(of: "// comment").location
        #expect(color(at: oldSuffix, in: surface) == EditorPalette.comment)
        insert("more ", at: 0, in: surface)
        #expect(color(at: oldSuffix + 5, in: surface) == EditorPalette.comment)
        #expect(color(at: oldSuffix + 4, in: surface) == nil)
        #expect(surface.textView.textStorage?.attribute(.foregroundColor, at: oldSuffix + 5, effectiveRange: nil) as? NSColor == EditorPalette.text)
        #expect(surface.textView.typingAttributes[.foregroundColor] as? NSColor == EditorPalette.text)
    }

    @Test
    @MainActor
    func testNativeMarkedTextSurvivesRepresentableUpdates() {
        let surface = makeSurface()
        let document = UUID()
        let source = "start "
        var latest = source
        surface.onEdit = { latest = $0 }
        show(document, source, in: surface)
        surface.textView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0),
                                       replacementRange: NSRange(location: 6, length: 0))
        #expect(surface.textView.hasMarkedText())
        show(document, source, in: surface)
        #expect(surface.textView.hasMarkedText())
        #expect(surface.textView.string == "start に")
        surface.textView.insertText("日本", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!surface.textView.hasMarkedText())
        #expect(surface.textView.string == "start 日本")
        #expect(latest == "start 日本")
    }

    @Test
    @MainActor
    func testTypedDelimitersPairNestAndSkipTheirClosers() {
        let (window, surface) = pairingEditor("前🙂 ")
        let start = "前🙂 ".utf16.count
        var edits: [String] = []
        surface.onEdit = { edits.append($0) }
        type("$", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.string == "前🙂 $$")
        #expect(surface.textView.selectedRange() == NSRange(location: start + 1, length: 0))
        #expect(edits == ["前🙂 $$"], "Publish the pair in one source edit")
        type("(", key: 25, modifiers: .shift, in: window)
        type("(", key: 25, modifiers: .shift, in: window)
        type("x", key: 7, in: window)
        #expect(surface.textView.string == "前🙂 $((x))$")
        #expect(surface.textView.selectedRange() == NSRange(location: start + 4, length: 0))
        let revision = surface.editRevision
        type(")", key: 29, modifiers: .shift, in: window)
        type(")", key: 29, modifiers: .shift, in: window)
        type("$", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.selectedRange() == NSRange(location: start + 7, length: 0))
        #expect(surface.textView.string == "前🙂 $((x))$")
        #expect(surface.editRevision == revision, "Typing existing closers only moves the caret")
        type("(", key: 25, modifiers: .shift, in: window)
        #expect(surface.textView.string == "前🙂 $((x))$()")
        #expect(surface.textView.selectedRange() == NSRange(location: start + 8, length: 0))
    }

    @Test
    @MainActor
    func testBracketsNestAndQuotesSkipInMarkupCodeAndMath() {
        let (window, surface) = pairingEditor("前🙂 #emph")
        type("[", key: 33, in: window)
        type("[", key: 33, in: window)
        type("a", key: 0, in: window)
        #expect(surface.textView.string == "前🙂 #emph[[a]]")
        let revision = surface.editRevision
        type("]", key: 30, in: window)
        type("]", key: 30, in: window)
        #expect(surface.textView.selectedRange().location == surface.textView.string.utf16.count)
        #expect(surface.editRevision == revision)

        for prefix in ["前🙂 ", "#text(", "$ "] {
            let (window, surface) = pairingEditor(prefix)
            type("\"", key: 39, modifiers: .shift, in: window)
            #expect(surface.textView.string == prefix + "\"\"")
            #expect(surface.textView.selectedRange().location == prefix.utf16.count + 1)
            type("a", key: 0, in: window)
            let revision = surface.editRevision
            type("\"", key: 39, modifiers: .shift, in: window)
            #expect(surface.textView.string == prefix + "\"a\"")
            #expect(surface.textView.selectedRange().location == prefix.utf16.count + 3)
            #expect(surface.editRevision == revision)
        }
    }

    @Test
    @MainActor
    func testTypedDelimiterWrapsUnicodeSelectionAndUndoesAtomically() throws {
        for (opening, closing, key, modifiers): (String, String, UInt16, NSEvent.ModifierFlags) in [
            ("*", "*", 28, .shift), ("$", "$", 21, .shift), ("(", ")", 25, .shift), ("[", "]", 33, []), ("\"", "\"", 39, .shift)
        ] {
            let selected = "🙂e\u{301}\n文"
            let before = "前" + selected + "尾"
            let after = "前" + opening + selected + closing + "尾"
            let (window, surface) = pairingEditor(before)
            let range = NSRange(location: 1, length: selected.utf16.count)
            surface.textView.setSelectedRange(range)
            let undo = try #require(surface.textView.undoManager)
            type(opening, key: key, modifiers: modifiers, in: window)
            #expect(surface.textView.string.utf8.elementsEqual(after.utf8))
            #expect(surface.textView.selectedRange() == NSRange(location: 2, length: range.length))
            undo.undo()
            #expect(surface.textView.string.utf8.elementsEqual(before.utf8))
            #expect(surface.textView.selectedRange() == range)
            #expect(!undo.canUndo)
            undo.redo()
            #expect(surface.textView.string.utf8.elementsEqual(after.utf8))
        }
    }

    @Test @MainActor
    func boldWrapsWholeLineWithoutIndentationOrNewline() throws {
        for star in ["*", "＊"] {
            let line = "  重点🙂  \r\n"
            let (window, surface) = pairingEditor(line + "下一行")
            let text = surface.textView
            let range = NSRange(location: 0, length: line.utf16.count)
            text.setSelectedRange(range)
            let undo = try #require(text.undoManager)
            type(star, key: 28, modifiers: .shift, in: window)
            #expect(text.string == "  *重点🙂*  \r\n下一行")
            #expect(text.selectedRange() == NSRange(location: 3, length: 4))
            undo.undo()
            #expect(text.string == line + "下一行" && text.selectedRange() == range && !undo.canUndo)
            undo.redo()
            #expect(text.string == "  *重点🙂*  \r\n下一行")
        }
    }

    @Test @MainActor
    func starStaysLiteralWithoutSelectionAndInNonMarkupContexts() {
        let (window, surface) = pairingEditor("正文")
        type("*", key: 28, modifiers: .shift, in: window)
        #expect(surface.textView.string == "正文*")
        for prefix in ["$x ", "#let n = ", "// ", "`", "#text(\"", "\\"] {
            let (w, editor) = pairingEditor(prefix + "x")
            editor.textView.setSelectedRange(NSRange(location: prefix.utf16.count, length: 1))
            type("*", key: 28, modifiers: .shift, in: w)
            #expect(editor.textView.string == prefix + "*")
        }
        let (w, editor) = pairingEditor("#block[笔记]")
        editor.textView.setSelectedRange(NSRange(location: 7, length: 2))
        type("*", key: 28, modifiers: .shift, in: w)
        #expect(editor.textView.string == "#block[*笔记*]")
    }

    @Test
    @MainActor
    func testDollarDoesNotPairEscapesLiteralsOrMathClosers() {
        for prefix in ["// ", "/* nested /* comment */\n", "`````typ\n", "#text(\"", "$ \"",
                       "\\", "\\\\\\", "$ x", "$#x", "$\nalpha"] {
            let (window, surface) = pairingEditor(prefix)
            type("$", key: 21, modifiers: .shift, in: window)
            #expect(surface.textView.string == prefix + "$", "Dollar should be literal or a closer after \(prefix.debugDescription)")
            #expect(surface.textView.selectedRange() == NSRange(location: prefix.utf16.count + 1, length: 0))
        }
        for prefix in ["\\\\", "/* comment */ ", "#let eq = ", "$x$ "] {
            let (window, surface) = pairingEditor(prefix)
            type("$", key: 21, modifiers: .shift, in: window)
            #expect(surface.textView.string == prefix + "$$", "Dollar should open math after \(prefix.debugDescription)")
        }
    }

    @Test
    @MainActor
    func testBracketsAndQuotesDoNotInterfereWithLiteralsOrEscapes() {
        for prefix in ["// ", "/* nested /* comment */\n", "`````typ\n", "\\"] {
            let (bracketWindow, bracketEditor) = pairingEditor(prefix)
            type("[", key: 33, in: bracketWindow)
            #expect(bracketEditor.textView.string == prefix + "[")
            let (quoteWindow, quoteEditor) = pairingEditor(prefix)
            type("\"", key: 39, modifiers: .shift, in: quoteWindow)
            #expect(quoteEditor.textView.string == prefix + "\"")
        }
        let (window, surface) = pairingEditor("#text(")
        type("\"", key: 39, modifiers: .shift, in: window)
        type("[", key: 33, in: window)
        type("\\", key: 42, in: window)
        type("\"", key: 39, modifiers: .shift, in: window)
        #expect(surface.textView.string == "#text(\"[\\\"\"")
        #expect(surface.textView.selectedRange().location == surface.textView.string.utf16.count - 1)
        type("\"", key: 39, modifiers: .shift, in: window)
        #expect(surface.textView.selectedRange().location == surface.textView.string.utf16.count)
    }

    @Test
    @MainActor
    func testSpaceMakesAnEmptyMathPairDisplayMathWithOneUndo() throws {
        let prefix = "前🙂 "
        let start = prefix.utf16.count
        let (window, surface) = pairingEditor(prefix)
        let undo = try #require(surface.textView.undoManager)
        var edits: [String] = []
        surface.onEdit = { edits.append($0) }
        type("$", key: 21, modifiers: .shift, in: window)
        type(" ", key: 49, in: window)
        #expect(edits == [prefix + "$$", prefix + "$  $"])
        #expect(surface.textView.selectedRange() == NSRange(location: start + 2, length: 0))
        undo.undo()
        #expect(surface.textView.string == prefix + "$$")
        #expect(surface.textView.selectedRange() == NSRange(location: start + 1, length: 0))
        undo.redo()
        #expect(surface.textView.string == prefix + "$  $")
        surface.textView.setSelectedRange(NSRange(location: start + 2, length: 0))
        type("x", key: 7, in: window)
        #expect(surface.textView.string == prefix + "$ x $")
        let revision = surface.editRevision
        type("$", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.string == prefix + "$ x $")
        #expect(surface.textView.selectedRange().location == start + 5)
        #expect(surface.editRevision == revision)
    }

    @Test
    @MainActor
    func testSpaceKeepsNonEmptyMathBoundariesAndLiteralPairsUntouched() {
        for text in ["$x$$y$", "// $$", "`$$`", "#text(\"$$\")", "\\$$", "$x$", "a  b"] {
            let (window, surface) = pairingEditor(text)
            let source = text as NSString
            let pair = source.range(of: "$$")
            let caret = pair.location != NSNotFound ? pair.location + 1 : 2
            surface.textView.setSelectedRange(NSRange(location: caret, length: 0))
            type(" ", key: 49, in: window)
            #expect(surface.textView.string == source.replacingCharacters(in: NSRange(location: caret, length: 0), with: " "))
        }
    }

    @Test
    @MainActor
    func testBackspaceRestoresInlineMathFromAnEmptyDisplayPair() throws {
        let (window, surface) = pairingEditor("")
        let undo = try #require(surface.textView.undoManager)
        type("$", key: 21, modifiers: .shift, in: window)
        type(" ", key: 49, in: window)
        type("\u{7f}", key: 51, in: window)
        #expect(surface.textView.string == "$$")
        #expect(surface.textView.selectedRange().location == 1)
        undo.undo()
        #expect(surface.textView.string == "$  $")
    }

    @Test
    @MainActor
    func testTypedBackspaceRemovesEmptyPairsInOneUndo() throws {
        for (opening, pair, key, modifiers): (String, String, UInt16, NSEvent.ModifierFlags) in [
            ("$", "$$", 21, .shift), ("(", "()", 25, .shift), ("[", "[]", 33, []), ("\"", "\"\"", 39, .shift)
        ] {
            let (window, surface) = pairingEditor("前🙂")
            let undo = try #require(surface.textView.undoManager)
            type(opening, key: key, modifiers: modifiers, in: window)
            type("\u{7f}", key: 51, in: window)
            #expect(surface.textView.string == "前🙂")
            #expect(surface.textView.selectedRange() == NSRange(location: 3, length: 0))
            undo.undo()
            #expect(surface.textView.string == "前🙂" + pair)
            #expect(surface.textView.selectedRange() == NSRange(location: 3, length: 2), "Native undo selects the restored deletion")
            undo.undo()
            #expect(surface.textView.string == "前🙂")
        }
    }

    @Test
    @MainActor
    func testNonKeyboardAndMarkedDelimiterInputStaysLiteral() throws {
        let (window, surface) = pairingEditor("")
        _ = window // Keep the off-screen input context alive for composition.
        insert("$", at: 0, in: surface)
        #expect(surface.textView.string == "$")
        surface.textView.setMarkedText("数", selectedRange: NSRange(location: 1, length: 0),
                                       replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(surface.textView.hasMarkedText())
        surface.textView.insertText("(", replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(!surface.textView.hasMarkedText())
        #expect(surface.textView.string == "$(")

        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("$", forType: .string)
        surface.textView.setSelectedRange(NSRange(location: 0, length: 0))
        let undo = try #require(surface.textView.undoManager)
        undo.beginUndoGrouping()
        let pasted = surface.textView.readSelection(from: pasteboard, type: .string)
        undo.endUndoGrouping()
        #expect(pasted)
        #expect(surface.textView.string == "$$(")
    }

    @Test
    @MainActor
    func testWrapToggleChangesLayoutAndKeepsGutterIndependent() {
        let surface = makeSurface()
        let document = UUID()
        let text = String(repeating: "A very long line of Typst source. ", count: 45) + "\nnext\n"
        show(document, text, in: surface)
        surface.layoutManager.ensureLayout(for: surface.textContainer)
        var wrapped: [(line: Int, first: Bool)] = []
        surface.visibleFragments(in: NSRect(x: 0, y: 0, width: 440, height: 2500)) { line, first, _ in
            wrapped.append((line, first))
        }
        #expect(wrapped.filter { $0.line == 0 }.count > 2)
        #expect(wrapped.filter { $0.line == 0 && $0.first }.count == 1)
        #expect(wrapped.filter { $0.line == 2 && $0.first }.count == 1)

        show(document, text, wraps: false, in: surface)
        surface.layoutManager.ensureLayout(for: surface.textContainer)
        #expect(surface.scrollView.hasHorizontalScroller)
        #expect(surface.layoutManager.usedRect(for: surface.textContainer).width > surface.scrollView.contentSize.width * 2)
        #expect(surface.textView.frame.width > surface.scrollView.contentSize.width * 2)
        var unwrapped = 0
        surface.visibleFragments(in: NSRect(x: 0, y: 0, width: 440, height: 100)) { line, _, _ in
            if line == 0 { unwrapped += 1 }
        }
        #expect(unwrapped == 1)
    }

    @Test
    @MainActor
    func testExplicitFocusWaitsForAttachmentAndVisibilityAndDoesNotStealAgain() async {
        let surface = makeSurface()
        let document = UUID()
        let request = UUID()
        let source = "= Hello\nTyping test"
        show(document, source, focusRequest: request, in: surface)
        await drainMainQueue()

        surface.isHidden = true
        let (window, alternate) = attachForFocusTest(surface)
        await drainMainQueue()
        window.simulatesKeyWindow = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await drainMainQueue()
        #expect(window.firstResponder === alternate)

        surface.isHidden = false
        await drainMainQueue()
        #expect(window.firstResponder === surface.textView)

        _ = window.makeFirstResponder(alternate)
        show(document, source, focusRequest: request, in: surface)
        await drainMainQueue()
        #expect(window.firstResponder === alternate)

        var bound = source
        surface.onEdit = { bound = $0 }
        show(document, source, jump: EditorJump(line: 2, column: 1, length: 6), focusRequest: request, in: surface)
        await drainMainQueue()
        #expect(window.firstResponder === surface.textView)
        #expect(surface.textView.selectedRange() == NSRange(location: 8, length: 6))
        let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: window.windowNumber, context: nil, characters: "a",
                                   charactersIgnoringModifiers: "a", isARepeat: false, keyCode: 0)!
        window.firstResponder?.keyDown(with: key)
        #expect(bound == "= Hello\na test")
    }

    @Test
    @MainActor
    func testCanceledFocusDoesNotMoveResponderWhenWindowBecomesKey() async {
        let surface = makeSurface()
        let document = UUID()
        let (window, alternate) = attachForFocusTest(surface)
        show(document, "Test", focusRequest: UUID(), in: surface)
        await drainMainQueue()
        #expect(window.firstResponder === alternate)
        show(document, "Test", in: surface)
        window.simulatesKeyWindow = true
        NotificationCenter.default.post(name: NSWindow.didBecomeKeyNotification, object: window)
        await drainMainQueue()
        #expect(window.firstResponder === alternate)
    }

    @Test @MainActor
    func yenKeyUsesDollarPairingSelectionDisplayMathAndUndo() throws {
        for key in ["￥", "¥", "$", "＄"] {
            let prefix = "结论是🙂"
            let (window, surface) = pairingEditor(prefix)
            let text = surface.textView
            let undo = try #require(text.undoManager)
            type(key, key: 21, modifiers: .shift, in: window)
            #expect(text.string == prefix + "$$")
            #expect(text.selectedRange().location == prefix.utf16.count + 1)
            undo.undo()
            #expect(text.string == prefix && !undo.canUndo)
            undo.redo()
            #expect(text.string == prefix + "$$")
            text.setSelectedRange(NSRange(location: prefix.utf16.count + 1, length: 0))
            type(" ", key: 49, in: window)
            type("x", key: 7, in: window)
            let revision = surface.editRevision
            type(key, key: 21, modifiers: .shift, in: window)
            #expect(surface.editRevision == revision && text.string == prefix + "$ x $")
            #expect(text.selectedRange().location == text.string.utf16.count)
            type("$", key: 21, modifiers: [.shift, .option], in: window)
            #expect(text.string == prefix + "$ x $¥")
        }
        let (window, surface) = pairingEditor("选中🙂")
        let length = surface.textView.string.utf16.count
        surface.textView.setSelectedRange(NSRange(location: 0, length: length))
        type("￥", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.string == "$选中🙂$")
        #expect(surface.textView.selectedRange() == NSRange(location: 1, length: length))
    }

    @Test @MainActor
    func currencyLayoutsAndLiteralContextsKeepTheirOriginalKeys() {
        for prefix in ["// ", "/* nested /* x */\n", "```typ\n", "#text(\"", "$ \"", "\\", "\\\\\\"] {
            let (window, surface) = pairingEditor(prefix)
            type("¥", key: 21, modifiers: .shift, in: window)
            #expect(surface.textView.string == prefix + "¥")
        }
        let (window, surface) = pairingEditor("")
        type("¥", key: 16, modifiers: .option, in: window)
        type("¥", key: 21, in: window)
        type("4", key: 21, modifiers: .shift, in: window)
        type("€", key: 21, modifiers: .shift, in: window)
        surface.input.settings.smartDelimiters = false
        type("￥", key: 21, modifiers: .shift, in: window)
        #expect(surface.textView.string == "¥¥4€￥")
    }

    @Test @MainActor
    func widePunctuationUsesNativeParenthesisPairsOnlyInMath() throws {
        let prefix = "正文\n$\n"
        let (window, surface) = pairingEditor(prefix)
        let text = surface.textView
        type("（", key: 25, modifiers: .shift, in: window)
        #expect(text.string == prefix + "()" && text.selectedRange().location == prefix.utf16.count + 1)
        type("\u{7f}", key: 51, in: window)
        #expect(text.string == prefix)
        type("（", key: 25, modifiers: .shift, in: window)
        for character in "，：；＝＋。－＊／" { type(String(character), key: 43, in: window) }
        let revision = surface.editRevision
        type("）", key: 29, modifiers: .shift, in: window)
        #expect(text.string == prefix + "(,:;=+.-*/)")
        #expect(text.selectedRange().location == text.string.utf16.count && surface.editRevision == revision)
        surface.input.settings.smartPunctuation = false
        type("，", key: 43, in: window)
        #expect(text.string.hasSuffix(")，"))
        for literal in ["说明", "// $", "/* $\n", "```typ\n$", "\\$", "$\\", "$ // ", "$ \"", "$ `", "$#text[中文", "$#f(", "#let eq = \""] {
            let (w, editor) = pairingEditor(literal)
            type("，", key: 43, in: w)
            #expect(editor.textView.string == literal + "，", "Literal at \(literal)")
        }
    }

    @Test @MainActor
    func compositionCommitsPasteAndProgrammaticInsertionsAreLiteral() throws {
        let (window, surface) = pairingEditor("$")
        let text = surface.textView
        let undo = try #require(text.undoManager)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.setString("（", forType: .string)
        undo.beginUndoGrouping()
        #expect(text.readSelection(from: pasteboard, type: .string))
        text.setMarkedText("拼", selectedRange: NSRange(location: 1, length: 0),
                           replacementRange: NSRange(location: NSNotFound, length: 0))
        #expect(text.hasMarkedText())
        text.insertText("，", replacementRange: NSRange(location: NSNotFound, length: 0))
        text.insertText("¥￥，", replacementRange: NSRange(location: NSNotFound, length: 0))
        undo.endUndoGrouping()
        #expect(window.firstResponder === text && text.string == "$（，¥￥，")
    }

    @Test @MainActor
    func cursorIndicatorAndInputSessionTrackFinalSelectionFocusAndDocuments() async throws {
        let keys = TestKeyboard()
        let surface = makeSurface(keyboard: keys)
        let (window, alternate) = attachForFocusTest(surface)
        window.simulatesKeyWindow = true
        let text = surface.textView
        let badge = surface.input.indicator
        surface.input.settings.indicator = .always
        let doc = UUID()
        show(doc, "正文", in: surface)
        _ = window.makeFirstResponder(text)
        text.setSelectedRange(NSRange(location: 2, length: 0))
        await drainMainQueue()
        #expect(!badge.isHidden && badge.title == "中" && badge.hitTest(.zero) == nil)
        type("￥", key: 21, modifiers: .shift, in: window)
        await drainMainQueue()
        #expect(keys.requests.isEmpty && badge.title == "ƒ 中")
        surface.input.settings.switchSources = true
        await drainMainQueue()
        #expect(keys.requests == [TestKeyboard.abc] && badge.title == "ƒ A")
        type("x", key: 7, in: window)
        await drainMainQueue()
        #expect(!badge.isHidden && surface.bounds.contains(badge.frame))
        #expect(surface.completions.panel.isHidden || !surface.completions.panel.frame.intersects(badge.frame))
        type("$", key: 21, modifiers: .shift, in: window)
        await drainMainQueue()
        #expect(keys.requests == [TestKeyboard.abc, TestKeyboard.pinyin] && badge.title == "中")
        text.setSelectedRange(NSRange(location: 3, length: 1))
        await drainMainQueue()
        #expect(badge.isHidden && keys.requests.count == 2)
        text.setSelectedRange(NSRange(location: 3, length: 0))
        await drainMainQueue()
        #expect(keys.requests.count == 3)
        keys.selected = TestKeyboard.pinyin
        NotificationCenter.default.post(name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
        await drainMainQueue()
        #expect(badge.title == "ƒ 中" && keys.requests.count == 3)
        text.setMarkedText("选", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        await drainMainQueue()
        #expect(text.hasMarkedText() && badge.isHidden && keys.requests.count == 3)
        text.unmarkText()
        await drainMainQueue()
        #expect(!badge.isHidden && keys.requests.count == 3)
        show(UUID(), "#let n = 2", in: surface)
        text.setSelectedRange(NSRange(location: 7, length: 0))
        await drainMainQueue()
        #expect(keys.requests.count == 4 && keys.selected == TestKeyboard.abc)
        show(UUID(), "普通文本", in: surface)
        await drainMainQueue()
        #expect(keys.requests.count == 5 && keys.selected == TestKeyboard.pinyin)
        _ = window.makeFirstResponder(alternate)
        await drainMainQueue()
        #expect(badge.isHidden && window.firstResponder === alternate)
        surface.input.settings.indicator = .off
        _ = window.makeFirstResponder(text)
        await drainMainQueue()
        #expect(badge.isHidden)
    }

    @Test @MainActor
    func temporaryBadgeExpiresAndInactiveWindowNeverChangesInputSource() async throws {
        let keyboard = TestKeyboard()
        let surface = makeSurface(keyboard: keyboard)
        let (window, _) = attachForFocusTest(surface)
        window.simulatesKeyWindow = true
        show(UUID(), "$x$", in: surface)
        _ = window.makeFirstResponder(surface.textView)
        await drainMainQueue()
        let badge = surface.input.indicator
        #expect(!badge.isHidden)
        try await Task.sleep(for: .milliseconds(950))
        #expect(badge.isHidden)
        keyboard.selected = TestKeyboard.us
        NotificationCenter.default.post(name: NSTextInputContext.keyboardSelectionDidChangeNotification, object: nil)
        await drainMainQueue()
        #expect(badge.title == "A" && !badge.isHidden)
        keyboard.selected = TestKeyboard.pinyin
        surface.input.settings.switchSources = true
        surface.textView.setSelectedRange(NSRange(location: 1, length: 0))
        await drainMainQueue()
        #expect(keyboard.requests == [TestKeyboard.abc])
        window.simulatesKeyWindow = false
        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        surface.textView.setSelectedRange(NSRange(location: 3, length: 0))
        await drainMainQueue()
        #expect(badge.isHidden && keyboard.requests.count == 1)
    }

    @MainActor
    private func attachForFocusTest(_ surface: EditorSurface) -> (FocusTestWindow, FocusTestView) {
        let window = FocusTestWindow(contentRect: surface.frame, styleMask: [.titled], backing: .buffered, defer: false)
        let root = NSView(frame: surface.frame)
        let alternate = FocusTestView(frame: NSRect(x: 0, y: 0, width: 20, height: 20))
        root.addSubview(surface)
        root.addSubview(alternate)
        window.contentView = root
        _ = window.makeFirstResponder(alternate)
        return (window, alternate)
    }

    @MainActor
    private func drainMainQueue() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @MainActor
    private func pairingEditor(_ source: String) -> (FocusTestWindow, EditorSurface) {
        let surface = makeSurface()
        let (window, _) = attachForFocusTest(surface)
        show(UUID(), source, in: surface)
        _ = window.makeFirstResponder(surface.textView)
        surface.textView.setSelectedRange(NSRange(location: source.utf16.count, length: 0))
        surface.textView.undoManager?.groupsByEvent = false
        return (window, surface)
    }

    @MainActor
    private func type(_ characters: String, key: UInt16, modifiers: NSEvent.ModifierFlags = [], in window: NSWindow) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0,
                                    windowNumber: window.windowNumber, context: nil, characters: characters,
                                    charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key)!
        let undo = window.firstResponder?.undoManager
        undo?.beginUndoGrouping()
        window.firstResponder?.keyDown(with: event)
        undo?.endUndoGrouping()
    }

    @MainActor
    private func makeSurface(keyboard: KeyboardSources? = nil) -> EditorSurface {
        _ = NSApplication.shared
        let surface = EditorSurface(keyboard: keyboard)
        surface.frame = NSRect(x: 0, y: 0, width: 440, height: 300)
        return surface
    }

    @MainActor
    private func show(_ id: UUID, _ text: String, jump: EditorJump? = nil,
                      wraps: Bool = true, diagnostics: [EditorDiagnostic] = [], focusRequest: UUID? = nil,
                      in surface: EditorSurface) {
        surface.update(documentID: id, source: text, jump: jump, fontSize: 13, wrapsLines: wraps,
                       fontName: nil, diagnostics: diagnostics, focusRequest: focusRequest)
        surface.layoutSubtreeIfNeeded()
    }

    @MainActor
    private func insert(_ text: String, at location: Int, in surface: EditorSurface) {
        let undo = surface.textView.undoManager!
        undo.groupsByEvent = false
        undo.beginUndoGrouping()
        let range = NSRange(location: location, length: 0)
        surface.textView.setSelectedRange(range)
        surface.textView.insertText(text, replacementRange: range)
        undo.endUndoGrouping()
    }

    @MainActor
    private func color(at location: Int, in surface: EditorSurface) -> NSColor? {
        surface.layoutManager.temporaryAttribute(.foregroundColor, atCharacterIndex: location, effectiveRange: nil) as? NSColor
    }
}

// Off-screen window: tests exercise the native responder chain without activating the test runner.
@MainActor
private final class FocusTestWindow: NSWindow {
    var simulatesKeyWindow = false
    override var isKeyWindow: Bool { simulatesKeyWindow }
}

@MainActor
private final class FocusTestView: NSView {
    override var acceptsFirstResponder: Bool { true }
}
