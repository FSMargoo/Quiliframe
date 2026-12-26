import AppKit

@MainActor
enum EditorPalette {
    static let background = color(0x2B2B2B)
    static let text = color(0xD3D3D3)
    static let active = color(0x313131)
    static let divider = color(0x363636)
    static let muted = color(0x919191)
    static let comment = color(0x83AB7D)
    static let teal = color(0x73C4BA)
    static let string = color(0xD5B485)
    static let keyword = color(0x83B8E8)
    static let heading = color(0xE5E5E5)
    static let number = color(0xD2A78A)
    static let label = color(0xCBA7CA)
    static let math = color(0xA8B7D6)
    static let punctuation = color(0xBEBEBE)
    static let selection = color(0x394F65)
    static let match = color(0x425554)
    static let matchBorder = color(0x739C98)

    static func color(_ kind: TypstLexer.Kind) -> NSColor {
        switch kind {
        case .comment: return comment
        case .string, .raw: return string
        case .directive, .call, .link: return teal
        case .keyword: return keyword
        case .heading: return heading
        case .number: return number
        case .label: return label
        case .math: return math
        case .punctuation: return punctuation
        }
    }

    static func color(_ severity: EditorDiagnostic.Severity) -> NSColor {
        switch severity {
        case .note: return math
        case .warning: return number
        case .error: return color(0xFA8F93)
        }
    }

    private static func color(_ hex: Int) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

@MainActor
final class SourceTextView: NSTextView {
    weak var surface: EditorSurface?
    private var processingTyping = false
    private var keyCharacters: String?
    private var typedText: String?

    override func keyDown(with event: NSEvent) {
        if surface?.completions.consume(event) == true { return }
        surface?.input.beganTyping()
        if (event.characters == "*" || event.characters == "＊"),
           event.modifierFlags.intersection([.command, .control, .option, .function]).isEmpty,
           wrapStrongSelection() { return }
        let before = surface?.editRevision
        processingTyping = !hasMarkedText() && event.modifierFlags.intersection([.command, .control]).isEmpty
        keyCharacters = processingTyping ? event.characters : nil
        typedText = nil
        if processingTyping, isEditable, selectedRanges.count == 1, let surface, surface.input.enabled,
           let key = surface.input.settings.replacement(for: event, at: surface.inputSite(at: selectedRange().location)?.pairing) {
            let currentSelection = NSRange(location: NSNotFound, length: 0)
            if !handleTypingShortcut(key, replacementRange: currentSelection) {
                super.insertText(key, replacementRange: currentSelection)
            }
            typedText = key
        } else {
            super.keyDown(with: event)
        }
        processingTyping = false
        keyCharacters = nil
        let typed = typedText
        typedText = nil
        if before != surface?.editRevision, !hasMarkedText(), let typed, TypstCompletionContext.canTriggerAfterTyping(typed) {
            surface?.completions.request()
        }
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String
        let keyboardInput = processingTyping && !hasMarkedText() && text == keyCharacters
        keyCharacters = nil
        // Only ordinary key interpretation can apply typing shortcuts. Paste, completion commits,
        // and input-method replacements must always be passed to AppKit unchanged.
        if !keyboardInput || text.map({ handleTypingShortcut($0, replacementRange: replacementRange) }) != true {
            super.insertText(string, replacementRange: replacementRange)
        }
        if processingTyping { typedText = text }
    }

    // Strong markup is a selection command, not an auto-pair: a lone * is also
    // used for multiplication. Leave indentation and a selected line ending outside.
    private func wrapStrongSelection() -> Bool {
        let selection = selectedRange()
        guard selection.length > 0, isEditable, !hasMarkedText(), selectedRanges.count == 1,
              let surface, surface.input.enabled, let source = textStorage?.mutableString,
              selection.location <= source.length, selection.length <= source.length - selection.location else { return false }
        let content = CharacterSet.whitespacesAndNewlines.inverted
        let first = source.rangeOfCharacter(from: content, range: selection)
        guard first.location != NSNotFound, let site = surface.inputSite(at: first.location),
              site.scope == .prose, site.pairing == .markupOrCode else { return false }
        let last = source.rangeOfCharacter(from: content, options: .backwards, range: selection)
        let body = NSRange(location: first.location, length: NSMaxRange(last) - first.location)
        let replacement = source.substring(with: selection) as NSString
        let relative = NSRange(location: body.location - selection.location, length: body.length)
        let wrapped = replacement.replacingCharacters(in: relative, with: "*" + source.substring(with: body) + "*")
        replaceForTyping(wrapped, in: selection, selecting: NSRange(location: body.location + 1, length: body.length))
        return true
    }

    private enum Delimiter: UInt16 {
        case quote = 34, math = 36, parenthesis = 40, bracket = 91

        var closer: UInt16 {
            switch self {
            case .quote, .math: rawValue
            case .parenthesis: 41 // )
            case .bracket: 93 // ]
            }
        }

        func canOpen(at site: TypstLexer.PairingSite) -> Bool {
            site != .literal && site != .string && (self != .math || site != .math)
        }
    }

    private func handleTypingShortcut(_ text: String, replacementRange: NSRange) -> Bool {
        guard text.utf16.count == 1, let key = text.utf16.first else { return false }
        let delimiter = Delimiter(rawValue: key)
        guard delimiter != nil || key == 32 || key == 41 || key == 93,
              isEditable, selectedRanges.count == 1, let storage = textStorage, let surface else { return false }
        let selection = selectedRange()
        let caret = selection.location
        let source: NSString = storage.mutableString
        guard replacementRange.location == NSNotFound || replacementRange == selection,
              caret <= source.length, selection.length <= source.length - caret,
              SourceLineMap.scalarBoundary(at: caret, in: source) == caret,
              SourceLineMap.scalarBoundary(at: NSMaxRange(selection), in: source) == NSMaxRange(selection) else { return false }

        if key == 32 {
            // Only transform an empty equation, not the boundary between two equations.
            guard selection.length == 0, caret > 0, caret < source.length,
                  source.character(at: caret - 1) == Delimiter.math.rawValue,
                  source.character(at: caret) == Delimiter.math.closer,
                  let site = surface.inputSite(at: caret - 1)?.pairing, Delimiter.math.canOpen(at: site) else { return false }
            replaceForTyping("  ", in: replacementRange, selecting: NSRange(location: caret + 1, length: 0))
            return true
        }

        guard let site = surface.inputSite(at: caret)?.pairing,
              site != .literal, site != .string || delimiter == .quote else { return false }
        let closesMath = delimiter == .math && site == .math
        if selection.length == 0, caret < source.length, key == 41 || key == 93 || closesMath || delimiter == .quote {
            let next = source.character(at: caret)
            if next == key {
                skipCloser(to: caret + 1)
                return true
            }
            if closesMath, next == 32, caret + 1 < source.length, source.character(at: caret + 1) == key {
                skipCloser(to: caret + 2)
                return true
            }
        }

        guard let delimiter, delimiter.canOpen(at: site) else { return false }
        let closer = String(decoding: [delimiter.closer], as: UTF16.self)
        let selected = source.substring(with: selection)
        replaceForTyping(text + selected + closer, in: replacementRange,
                         selecting: NSRange(location: caret + 1, length: selection.length))
        return true
    }

    private func skipCloser(to location: Int) {
        breakUndoCoalescing()
        let after = NSRange(location: location, length: 0)
        setSelectedRange(after)
        scrollRangeToVisible(after)
    }

    private func replaceForTyping(_ text: String, in range: NSRange, selecting selection: NSRange? = nil) {
        // A single native replacement makes each shortcut one undoable edit.
        let revision = surface?.editRevision
        breakUndoCoalescing()
        super.insertText(text, replacementRange: range)
        if let selection, revision != surface?.editRevision {
            setSelectedRange(selection)
            scrollRangeToVisible(selection)
        }
        breakUndoCoalescing()
    }

    override func deleteBackward(_ sender: Any?) {
        let selection = selectedRange()
        let caret = selection.location
        if processingTyping, keyCharacters == "\u{7f}", !hasMarkedText(), isEditable,
           selectedRanges.count == 1, selection.length == 0, let storage = textStorage, let surface,
           caret > 0, caret < storage.length {
            let source: NSString = storage.mutableString
            let opening = source.character(at: caret - 1)
            let closing = source.character(at: caret)
            if let delimiter = Delimiter(rawValue: opening), closing == delimiter.closer,
               let site = surface.inputSite(at: caret - 1)?.pairing, delimiter.canOpen(at: site) {
                replaceForTyping("", in: NSRange(location: caret - 1, length: 2))
                return
            }
            if opening == 32, closing == 32, caret >= 2, caret + 1 < source.length,
               source.character(at: caret - 2) == Delimiter.math.rawValue,
               source.character(at: caret + 1) == Delimiter.math.closer,
               let site = surface.inputSite(at: caret - 2)?.pairing, Delimiter.math.canOpen(at: site) {
                replaceForTyping("", in: NSRange(location: caret - 1, length: 2))
                return
            }
        }
        super.deleteBackward(sender)
    }

    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        surface?.completions.dismiss()
        processingTyping = false
        surface?.input.indicator.hide()
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    override func unmarkText() {
        super.unmarkText()
        surface?.input.refresh()
    }

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { surface?.input.refresh(announce: true) }
        return result
    }

    override func resignFirstResponder() -> Bool {
        surface?.input.endSession()
        let result = super.resignFirstResponder()
        if result { surface?.completions.dismiss() } else { surface?.input.refresh() }
        return result
    }

    override func mouseDown(with event: NSEvent) {
        surface?.completions.dismiss()
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        if let surface {
            let visible = visibleRect
            surface.visibleFragments(in: dirtyRect) { line, _, fragment in
                guard line == surface.activeLine else { return }
                let row = NSRect(x: visible.minX, y: fragment.minY, width: visible.width, height: fragment.height)
                EditorPalette.active.setFill()
                row.intersection(dirtyRect).fill()
            }
        }
        super.draw(dirtyRect)
    }
}

@MainActor
final class LineNumberGutter: NSView {
    weak var surface: EditorSurface?
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { true }

    var numberFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)
    }

    override func draw(_ dirtyRect: NSRect) {
        let paintRect = dirtyRect.intersection(bounds)
        guard !paintRect.isEmpty else { return }
        EditorPalette.background.setFill()
        paintRect.fill()
        guard let surface else { return }
        let numberFont = numberFont
        let normal: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: EditorPalette.muted]
        let active: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: EditorPalette.text]
        let visible = surface.textView.convert(paintRect, from: self)
        surface.visibleFragments(in: visible) { line, first, fragment in
            let converted = convert(fragment, from: surface.textView)
            let current = line == surface.activeLine
            if current {
                EditorPalette.active.setFill()
                NSRect(x: 0, y: converted.minY, width: bounds.width, height: converted.height).intersection(paintRect).fill()
            }
            guard first else { return }
            if let severity = surface.gutterSeverities[line] {
                EditorPalette.color(severity).setFill()
                NSBezierPath(ovalIn: NSRect(x: 3, y: converted.midY - 1.75, width: 3.5, height: 3.5)).fill()
            }
            let number = String(line + 1) as NSString
            let attributes = current ? active : normal
            let size = number.size(withAttributes: attributes)
            let x = bounds.width - 6 - size.width
            let y = converted.minY + (converted.height - size.height) / 2
            number.draw(at: NSPoint(x: x.rounded(), y: y.rounded()), withAttributes: attributes)
        }
        EditorPalette.divider.setFill()
        let pixel = 1 / (window?.backingScaleFactor ?? 1)
        NSRect(x: bounds.maxX - pixel, y: paintRect.minY, width: pixel, height: paintRect.height).intersection(paintRect).fill()
    }
}

@MainActor
final class SourceLayoutManager: NSLayoutManager {
    struct Decoration {
        let range: NSRange
        let severity: EditorDiagnostic.Severity
    }

    var match: NSRange?
    var diagnostics: [Decoration] = []

    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if let match, let container = textContainers.first {
            let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            drawRects(for: NSIntersectionRange(match, visible), in: container, at: origin) { box in
                let path = NSBezierPath(roundedRect: box.insetBy(dx: -1, dy: 0.5), xRadius: 3, yRadius: 3)
                EditorPalette.match.setFill()
                path.fill()
                EditorPalette.matchBorder.setStroke()
                path.lineWidth = 0.6
                path.stroke()
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }

    override func drawGlyphs(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        super.drawGlyphs(forGlyphRange: glyphsToShow, at: origin)
        guard !diagnostics.isEmpty, let container = textContainers.first else { return }
        let visible = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
        for decoration in diagnostics {
            drawRects(for: NSIntersectionRange(decoration.range, visible), in: container, at: origin) { rect in
                // A line break can produce a selection rectangle to the container's far edge.
                // Limit the wave to the horizontal viewport even for unwrapped documents.
                let viewport = container.textView?.visibleRect ?? rect
                let box = rect.intersection(viewport.insetBy(dx: -2, dy: -2))
                guard box.width > 0, !box.isNull else { return }
                let wave = NSBezierPath()
                wave.lineWidth = 0.9
                wave.lineCapStyle = .round
                wave.lineJoinStyle = .round
                let y = box.maxY - 1.2
                wave.move(to: NSPoint(x: box.minX, y: y))
                var x = box.minX + 1.8
                var up = true
                while x < box.maxX {
                    wave.line(to: NSPoint(x: x, y: y + (up ? -1.3 : 0.3)))
                    x += 1.8
                    up.toggle()
                }
                wave.line(to: NSPoint(x: box.maxX, y: y))
                EditorPalette.color(decoration.severity).setStroke()
                wave.stroke()
            }
        }
    }

    private func drawRects(for characters: NSRange, in container: NSTextContainer, at origin: NSPoint, draw: (NSRect) -> Void) {
        guard characters.length > 0 else { return }
        let glyphs = glyphRange(forCharacterRange: characters, actualCharacterRange: nil)
        withoutActuallyEscaping(draw) { renderer in
            enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                renderer(rect.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
    }
}
