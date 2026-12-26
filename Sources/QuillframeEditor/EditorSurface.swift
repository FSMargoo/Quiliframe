import AppKit

@MainActor
final class EditorSurface: NSView, NSTextViewDelegate, NSTextStorageDelegate {
    let scrollView = NSScrollView()
    let textView: SourceTextView
    let layoutManager = SourceLayoutManager()
    let textContainer = NSTextContainer(size: NSSize(width: 800, height: CGFloat.greatestFiniteMagnitude))
    private let storage = NSTextStorage()
    private let gutter = LineNumberGutter()
    lazy var completions = EditorCompletions(surface: self)
    private let keyboard: KeyboardSources
    lazy var input = EditorInput(surface: self, keyboard: keyboard)
    private(set) var editRevision: UInt64 = 0
    private var syntax = IncrementalSyntax()
    private var cachedSite: (caret: Int, value: TypstLexer.InputSite)?
    private var sessions: [UUID: Session] = [:]
    private var activeID: UUID?
    private var updatingSource = false
    private var settingSelection = false
    private var pendingEdit: SourceLineMap.Edit?
    private var multiplePendingEdits = false
    private var scheduledChange = false
    private var scheduledSelection = false
    private var selectionStamp: SelectionStamp?
    private var lastReportedSelection: EditorPosition?
    private var consumedJumpID: UUID?
    private var lastFocusRequest: UUID?
    private var pendingFocus: FocusRequest?
    private var scheduledFocus = false
    private weak var focusWindow: NSWindow?
    private var diagnosticInput: [EditorDiagnostic] = []
    private var fontName: String?
    private var fontSize: CGFloat = 0
    private var wrapsLines = true
    private(set) var activeLine = 0
    private(set) var gutterSeverities: [Int: EditorDiagnostic.Severity] = [:]

    var onEdit: ((String) -> Void)?
    var selectionContext: (() -> UInt64)?
    var onSelection: ((EditorPosition, UInt64?) -> Void)?

    private struct SelectionStamp {
        let documentID: UUID
        let location: Int
        let editRevision: UInt64
        let context: UInt64?
    }

    private struct FocusRequest {
        let id: UUID
        let fromJump: Bool
    }

    @MainActor
    private final class Session {
        let undo = UndoManager()
        var source: String
        var selection: [NSValue] = [NSValue(range: NSRange(location: 0, length: 0))]
        var scroll = NSPoint.zero

        init(source: String) {
            self.source = source
            undo.levelsOfUndo = 128
        }
    }

    override var isFlipped: Bool { true }
    var codeFont: NSFont { textView.font ?? NSFont.monospacedSystemFont(ofSize: 10, weight: .regular) }

    init(keyboard: KeyboardSources? = nil) {
        self.keyboard = keyboard ?? SystemKeyboardSources()
        textContainer.lineFragmentPadding = 0
        textContainer.widthTracksTextView = true
        // On macOS 26, filling noncontiguous TextKit 1 layout holes can loop
        // when NSTextView becomes first responder and computes its caret rect.
        // Keep AppKit's contiguous default there; syntax updates remain local.
        if #unavailable(macOS 26) { layoutManager.allowsNonContiguousLayout = true }
        storage.addLayoutManager(layoutManager)
        layoutManager.addTextContainer(textContainer)
        // SwiftUI may supply the document before the first frame. A zero
        // text view minus the inset gives TextKit a negative wrapping width.
        let initialSize = NSSize(width: textContainer.size.width + 8, height: 1)
        textView = SourceTextView(frame: NSRect(origin: .zero, size: initialSize), textContainer: textContainer)
        super.init(frame: .zero)

        appearance = NSAppearance(named: .darkAqua)
        (self.keyboard as? SystemKeyboardSources)?.editor = textView
        textView.surface = self
        textView.delegate = self
        storage.delegate = self
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.usesFontPanel = false
        textView.usesFindBar = false
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isAutomaticTextCompletionEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.textContainerInset = NSSize(width: 4, height: 4)
        textView.backgroundColor = EditorPalette.background
        textView.drawsBackground = false
        textView.textColor = EditorPalette.text
        textView.insertionPointColor = EditorPalette.heading
        textView.selectedTextAttributes = [.backgroundColor: EditorPalette.selection, .foregroundColor: EditorPalette.heading]
        textView.isVerticallyResizable = true
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.autoresizingMask = [.width]
        textView.setAccessibilityLabel("Typst source editor")

        scrollView.borderType = .noBorder
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.backgroundColor = EditorPalette.background
        scrollView.drawsBackground = true
        scrollView.documentView = textView
        scrollView.scrollerKnobStyle = .light
        scrollView.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification,
                                               object: scrollView.contentView)
        gutter.surface = self
        // AppKit can invalidate beyond an unclipped view's bounds. Keep gutter paint out of the source viewport.
        gutter.clipsToBounds = true
        gutter.setAccessibilityElement(false)
        addSubview(scrollView)
        addSubview(gutter)
        addSubview(input.indicator)
        addSubview(completions.panel)
        configure(fontSize: 10, wrapsLines: true, fontName: nil)
    }

    required init?(coder: NSCoder) { nil }

    func update(documentID: UUID, source: String, jump: EditorJump?, fontSize: CGFloat,
                wrapsLines: Bool, fontName: String?, diagnostics: [EditorDiagnostic], focusRequest: UUID? = nil) {
        let switching = activeID != documentID
        if switching { cancelPendingFocus() }
        if switching, let old = activeID.flatMap({ sessions[$0] }) {
            if textView.hasMarkedText() {
                // Finalize the old document's composition before its storage is reused.
                updatingSource = true
                textView.unmarkText()
                updatingSource = false
            }
            input.endSession()
            didChangeSource(publishDeferred: true)
            textView.breakUndoCoalescing()
            old.selection = textView.selectedRanges
            old.scroll = scrollView.contentView.bounds.origin
        }
        let session = sessions[documentID] ?? Session(source: source)
        sessions[documentID] = session

        let configurationChanged = configure(fontSize: fontSize, wrapsLines: wrapsLines, fontName: fontName)
        let externalChange = !Self.sameSource(source, session.source)
        let replacing = switching || (externalChange && !textView.hasMarkedText())
        if replacing {
            completions.dismiss()
            activeID = documentID
            updatingSource = true
            if externalChange {
                textView.breakUndoCoalescing()
                session.undo.removeAllActions()
                session.source = source
            }
            if switching { lastReportedSelection = nil }
            let selection = switching ? session.selection : textView.selectedRanges
            let scroll = switching ? session.scroll : scrollView.contentView.bounds.origin
            pendingEdit = nil
            multiplePendingEdits = false
            layoutManager.match = nil
            storage.setAttributedString(NSAttributedString(string: source, attributes: sourceAttributes))
            textView.typingAttributes = sourceAttributes
            cachedSite = nil
            apply(syntax.reset(in: storage.string as NSString))
            restore(selection: selection, scroll: scroll)
            updatingSource = false
        }

        if replacing || diagnosticInput != diagnostics {
            diagnosticInput = diagnostics
            installDiagnostics()
        }
        if let pendingFocus, pendingFocus.id != (pendingFocus.fromJump ? jump?.id : focusRequest) {
            cancelPendingFocus()
        }
        if let focusRequest, focusRequest != lastFocusRequest {
            lastFocusRequest = focusRequest
            pendingFocus = FocusRequest(id: focusRequest, fromJump: false)
        }
        if let jump, jump.id != consumedJumpID {
            consumedJumpID = jump.id
            perform(jump)
            pendingFocus = FocusRequest(id: jump.id, fromJump: true)
        } else if jump == nil, layoutManager.match != nil {
            layoutManager.match = nil
            textView.setNeedsDisplay(textView.visibleRect)
        }
        scheduleFocus()
        if configurationChanged || replacing { gutter.needsDisplay = true }
        if replacing { input.refresh() }
        refreshSelection(forceDisplay: replacing)
    }

    @discardableResult
    private func configure(fontSize: CGFloat, wrapsLines: Bool, fontName: String?) -> Bool {
        let size = fontSize.isFinite ? min(max(fontSize, 8), 48) : 10
        let changesFont = self.fontSize != size || self.fontName != fontName
        let changesWrap = self.wrapsLines != wrapsLines
        guard (changesFont || changesWrap), !textView.hasMarkedText() else { return false }
        self.fontSize = size
        self.fontName = fontName
        self.wrapsLines = wrapsLines
        let newFont = fontName.flatMap { NSFont(name: $0, size: size) } ?? NSFont.monospacedSystemFont(ofSize: size, weight: .regular)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = (size / 11).rounded()
        paragraph.lineBreakMode = wrapsLines ? .byCharWrapping : .byClipping
        paragraph.defaultTabInterval = ceil(("    " as NSString).size(withAttributes: [.font: newFont]).width)
        paragraph.tabStops = []
        textView.defaultParagraphStyle = paragraph
        textView.font = newFont
        textView.typingAttributes = [.font: newFont, .foregroundColor: EditorPalette.text, .paragraphStyle: paragraph]
        if storage.length > 0 {
            storage.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: storage.length))
        }
        textView.isHorizontallyResizable = !wrapsLines
        textView.autoresizingMask = wrapsLines ? [.width] : []
        textContainer.widthTracksTextView = wrapsLines
        if !wrapsLines {
            textContainer.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        }
        scrollView.hasHorizontalScroller = !wrapsLines
        needsLayout = true
        gutter.needsDisplay = true
        return true
    }

    private var sourceAttributes: [NSAttributedString.Key: Any] {
        [.font: codeFont, .foregroundColor: EditorPalette.text, .paragraphStyle: textView.defaultParagraphStyle ?? .default]
    }

    override func layout() {
        super.layout()
        let digits = max(2, String(syntax.map.lines.count).count)
        let numberWidth = ceil((String(repeating: "0", count: digits) as NSString).size(withAttributes: [.font: gutter.numberFont]).width)
        let gutterWidth = min(max(27, 16 + numberWidth), max(bounds.width, 0))
        gutter.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        scrollView.frame = NSRect(x: gutterWidth, y: 0, width: max(0, bounds.width - gutterWidth), height: bounds.height)
        let viewport = scrollView.contentSize
        textView.minSize = NSSize(width: viewport.width, height: viewport.height)
        if wrapsLines {
            if textView.frame.width != viewport.width {
                textView.setFrameSize(NSSize(width: viewport.width, height: max(viewport.height, textView.frame.height)))
            }
        } else if textView.frame.width < viewport.width || textView.frame.height < viewport.height {
            textView.setFrameSize(NSSize(width: max(viewport.width, textView.frame.width),
                                         height: max(viewport.height, textView.frame.height)))
        }
        completions.reposition()
        input.reposition()
        scheduleFocus()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        input.endSession(restore: false)
        completions.dismiss()
        let notifications = NotificationCenter.default
        if let focusWindow {
            notifications.removeObserver(self, name: NSWindow.didBecomeKeyNotification, object: focusWindow)
            notifications.removeObserver(self, name: NSWindow.didResignKeyNotification, object: focusWindow)
        }
        focusWindow = window
        if let window {
            notifications.addObserver(self, selector: #selector(windowDidBecomeKey(_:)),
                                      name: NSWindow.didBecomeKeyNotification, object: window)
            notifications.addObserver(self, selector: #selector(windowDidResignKey(_:)),
                                      name: NSWindow.didResignKeyNotification, object: window)
        }
        scheduleFocus()
    }

    override func viewDidHide() {
        super.viewDidHide()
        input.endSession()
        completions.dismiss()
    }

    override func viewDidUnhide() {
        super.viewDidUnhide()
        input.refresh(announce: true)
        scheduleFocus()
    }

    func cancelPendingFocus() { pendingFocus = nil }

    @objc private func windowDidBecomeKey(_ notification: Notification) {
        scheduleFocus()
        input.refresh(announce: true)
    }
    @objc private func windowDidResignKey(_ notification: Notification) {
        completions.dismiss()
        input.endSession(restore: false)
    }

    private func scheduleFocus() {
        guard pendingFocus != nil, !scheduledFocus else { return }
        scheduledFocus = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledFocus = false
            guard self.pendingFocus != nil, let window = self.window, window.isKeyWindow,
                  !window.isMiniaturized, !self.textView.isHiddenOrHasHiddenAncestor,
                  !self.textView.visibleRect.isEmpty else { return }
            self.pendingFocus = nil
            if window.firstResponder !== self.textView { window.makeFirstResponder(self.textView) }
        }
    }

    @objc private func scrolled(_ notification: Notification) {
        gutter.needsDisplay = true
        completions.reposition()
        input.reposition()
    }

    func undoManager(for view: NSTextView) -> UndoManager? {
        activeID.flatMap { sessions[$0]?.undo }
    }

    nonisolated func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                                 range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        // The storage is private to this main-actor editor and sends the delegate call synchronously.
        MainActor.assumeIsolated { recordEdit(SourceLineMap.Edit(range: editedRange, delta: delta)) }
    }

    private func recordEdit(_ edit: SourceLineMap.Edit) {
        guard !updatingSource else { return }
        editRevision &+= 1
        cachedSite = nil
        if pendingEdit == nil {
            pendingEdit = edit
        } else {
            multiplePendingEdits = true
        }
        // Ordinary NSTextView changes arrive synchronously through textDidChange. The fallback also
        // keeps the gutter in sync with marked input and storage changes without that notification.
        if !scheduledChange {
            scheduledChange = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.scheduledChange = false
                self.didChangeSource()
            }
        }
    }

    func textDidChange(_ notification: Notification) {
        didChangeSource()
    }

    func textViewDidChangeSelection(_ notification: Notification) {
        guard !updatingSource, !settingSelection else { return }
        completions.selectionDidChange()
        input.refresh()
        if let match = layoutManager.match, match != textView.selectedRange() {
            layoutManager.match = nil
            textView.setNeedsDisplay(textView.visibleRect)
        }
        refreshSelection()
    }

    private func didChangeSource(publishDeferred: Bool = false) {
        guard !updatingSource, let edit = pendingEdit, let session = activeID.flatMap({ sessions[$0] }) else { return }
        completions.dismiss()
        let source = textView.string
        let oldDigits = String(syntax.map.lines.count).count
        let clearedDecorations = layoutManager.match != nil || !layoutManager.diagnostics.isEmpty
        layoutManager.match = nil
        apply(syntax.update(multiplePendingEdits ? nil : edit, in: source as NSString))
        pendingEdit = nil
        multiplePendingEdits = false
        if oldDigits != String(syntax.map.lines.count).count { needsLayout = true }
        // TextKit and the syntax pass already invalidate the edited range.
        // Only a moved current line or old decorations need a wider repaint.
        refreshSelection(forceDisplay: clearedDecorations)
        // Compiler diagnostics describe the previous revision. A new diagnostic input will install them.
        layoutManager.diagnostics = []
        gutterSeverities = [:]
        if !Self.sameSource(session.source, source) {
            session.source = source
            if let callback = onEdit {
                if publishDeferred { DispatchQueue.main.async { callback(source) } }
                else { callback(source) }
            }
        }
    }

    private func apply(_ paint: IncrementalSyntax.Paint) {
        if paint.range.length > 0 { layoutManager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: paint.range) }
        for span in paint.spans {
            layoutManager.addTemporaryAttribute(.foregroundColor, value: EditorPalette.color(span.kind), forCharacterRange: span.range)
        }
        gutter.needsDisplay = true
    }

    private func installDiagnostics() {
        let source = storage.string as NSString
        var decorations: [SourceLayoutManager.Decoration] = []
        var markers: [Int: EditorDiagnostic.Severity] = [:]
        for diagnostic in diagnosticInput where diagnostic.line > 0 && diagnostic.line <= syntax.map.lines.count {
            let line = diagnostic.line - 1
            let current = markers[line]
            if current == nil || diagnostic.severity.rawValue > current?.rawValue ?? -1 { markers[line] = diagnostic.severity }
            let range = syntax.map.range(line: diagnostic.line, column: diagnostic.column, length: max(diagnostic.length, 1), in: source)
            if range.length > 0 {
                decorations.append(SourceLayoutManager.Decoration(range: range, severity: diagnostic.severity))
            }
        }
        layoutManager.diagnostics = decorations.sorted { $0.severity.rawValue < $1.severity.rawValue }
        gutterSeverities = markers
        gutter.needsDisplay = true
        textView.setNeedsDisplay(textView.visibleRect)
    }

    private func restore(selection: [NSValue], scroll: NSPoint) {
        let source = storage.string as NSString
        let ranges = selection.map { value in
            let range = value.rangeValue
            let start = SourceLineMap.scalarBoundary(at: min(range.location, source.length), in: source)
            let end = SourceLineMap.scalarBoundary(at: min(NSMaxRange(range), source.length), in: source)
            return NSValue(range: NSRange(location: start, length: end - start))
        }
        if ranges.isEmpty { textView.setSelectedRange(NSRange(location: 0, length: 0)) }
        else { textView.selectedRanges = ranges }
        layoutSubtreeIfNeeded()
        // Laying out the restored selection first lets the clip view constrain a previously distant scroll point.
        textView.scrollRangeToVisible(textView.selectedRange())
        let clip = scrollView.contentView
        let proposed = NSRect(origin: scroll, size: clip.bounds.size)
        clip.scroll(to: clip.constrainBoundsRect(proposed).origin)
        scrollView.reflectScrolledClipView(clip)
    }

    private func perform(_ jump: EditorJump) {
        completions.dismiss()
        let source = storage.string as NSString
        let range = syntax.map.range(line: jump.line, column: jump.column, length: jump.length, in: source)
        textView.breakUndoCoalescing()
        layoutManager.match = range.length > 0 ? range : nil
        settingSelection = true
        textView.setSelectedRange(range)
        layoutSubtreeIfNeeded()
        textView.scrollRangeToVisible(range)
        settingSelection = false
        refreshSelection(forceDisplay: true)
    }

    private func refreshSelection(forceDisplay: Bool = false) {
        let location = textView.selectedRange().location
        let line = syntax.map.lineIndex(at: location)
        if line != activeLine || forceDisplay {
            activeLine = line
            gutter.needsDisplay = true
            textView.setNeedsDisplay(textView.visibleRect)
        }
        guard let activeID else { return }
        // Capture the caller's context at the native change, not when the
        // coalesced callback is delivered. An unrelated view refresh must not
        // turn an older selection into a newer user action.
        if selectionStamp?.documentID != activeID || selectionStamp?.location != location || selectionStamp?.editRevision != editRevision {
            input.refresh()
            selectionStamp = SelectionStamp(documentID: activeID, location: location, editRevision: editRevision,
                                            context: selectionContext?())
        }
        guard !scheduledSelection else { return }
        scheduledSelection = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.scheduledSelection = false
            guard let stamp = self.selectionStamp, stamp.documentID == self.activeID,
                  self.syntax.map.length == self.storage.length, let callback = self.onSelection else { return }
            let position = self.syntax.map.position(at: stamp.location, in: self.storage.string as NSString)
            if self.lastReportedSelection != position {
                self.lastReportedSelection = position
                callback(position, stamp.context)
            }
        }
    }

    func inputSite(at caret: Int) -> TypstLexer.InputSite? {
        guard activeID != nil, !updatingSource, pendingEdit == nil else { return nil }
        if let cachedSite, cachedSite.caret == caret { return cachedSite.value }
        guard let site = syntax.inputSite(in: storage.mutableString, at: caret) else { return nil }
        cachedSite = (caret, site)
        return site
    }

    func completionSnapshot(explicit: Bool) -> (documentID: UUID, caret: Int, source: String,
                                                 position: EditorPosition, context: TypstCompletionContext)? {
        didChangeSource()
        let selection = textView.selectedRange()
        guard let activeID, textView.selectedRanges.count == 1, selection.length == 0 else { return nil }
        let source = storage.string
        let indexed = source as NSString
        guard selection.location <= indexed.length,
              SourceLineMap.scalarBoundary(at: selection.location, in: indexed) == selection.location,
              let context = syntax.completionContext(in: indexed, at: selection.location, explicit: explicit) else { return nil }
        return (activeID, selection.location, source, syntax.map.position(at: selection.location, in: indexed), context)
    }

    func matchesCompletionSnapshot(documentID: UUID, source: String, caret: Int) -> Bool {
        activeID == documentID && textView.selectedRanges.count == 1 &&
            textView.selectedRange() == NSRange(location: caret, length: 0) && Self.sameSource(storage.string, source)
    }

    func completionBindingNames() -> [String] { syntax.bindingNames() }

    private static func sameSource(_ lhs: String, _ rhs: String) -> Bool {
        // Swift String equality treats differently normalized source as equal; preserve literal file text.
        var lhs = lhs
        var rhs = rhs
        return lhs.withUTF8 { left in
            rhs.withUTF8 { right in
                guard left.count == right.count else { return false }
                if left.baseAddress == right.baseAddress { return true }
                return left.elementsEqual(right)
            }
        }
    }

    /// Provides just the laid-out visible fragments, with y positions in the text view's coordinates.
    func visibleFragments(in rect: NSRect, _ visit: (Int, Bool, NSRect) -> Void) {
        let origin = textView.textContainerOrigin
        let containerRect = NSRect(x: 0, y: rect.minY - origin.y,
                                   width: max(textContainer.size.width < 1e6 ? textContainer.size.width : textView.frame.width, 1),
                                   height: rect.height)
        let glyphs = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        if glyphs.length > 0 {
            withoutActuallyEscaping(visit) { visitor in
                layoutManager.enumerateLineFragments(forGlyphRange: glyphs) { body, _, _, glyphRange, _ in
                    guard glyphRange.length > 0 else { return }
                    let location = self.layoutManager.characterIndexForGlyph(at: glyphRange.location)
                    let line = self.syntax.map.lineIndex(at: location)
                    visitor(line, self.syntax.map.lines[line].start == location, body.offsetBy(dx: origin.x, dy: origin.y))
                }
            }
        }
        let last = syntax.map.lines.count - 1
        if syntax.map.lines[last].start == syntax.map.length {
            var extra = layoutManager.extraLineFragmentRect
            if extra.height == 0, syntax.map.length == 0 {
                extra.size.height = layoutManager.defaultLineHeight(for: codeFont)
            }
            extra = extra.offsetBy(dx: origin.x, dy: origin.y)
            if extra.maxY > rect.minY && extra.minY < rect.maxY { visit(last, true, extra) }
        }
    }
}
