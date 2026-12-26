import AppKit

@MainActor
final class EditorCompletions {
    private struct Invocation {
        let id = UUID()
        let documentID: UUID
        let caret: Int
        let source: String
        let position: EditorPosition
        let context: TypstCompletionContext
        let explicit: Bool
    }

    weak var surface: EditorSurface?
    let panel = CompletionPanel(frame: .zero)
    var provider: EditorCompletionProvider?
    private var invocation: Invocation?
    private var candidates: [EditorCompletion] = []
    private var selection = 0
    private var task: Task<Void, Never>?
    private let limit = 24

    init(surface: EditorSurface) {
        self.surface = surface
        panel.onChoose = { [weak self] index in self?.accept(index) }
    }

    func request(explicit: Bool = false) {
        dismiss()
        guard let surface, canPresent,
              let snapshot = surface.completionSnapshot(explicit: explicit) else { return }
        let invocation = Invocation(documentID: snapshot.documentID, caret: snapshot.caret, source: snapshot.source,
                                    position: snapshot.position, context: snapshot.context, explicit: explicit)
        self.invocation = invocation
        guard let provider else {
            showFallback(for: invocation)
            return
        }
        task = Task { [weak self] in
            do {
                // Keep local input responsive and avoid an engine request per keystroke in a burst.
                if !explicit { try await Task.sleep(for: .milliseconds(65)) }
                try Task.checkCancellation()
                let source = invocation.source as NSString
                let byte = source.substring(to: invocation.caret).utf8.count
                let request = EditorCompletionRequest(documentID: invocation.documentID, source: invocation.source,
                    position: invocation.position, utf8Offset: byte, prefix: invocation.context.prefix, explicit: explicit)
                let results = try await provider(request)
                try Task.checkCancellation()
                self?.show(results, for: invocation)
            } catch {
                guard !Task.isCancelled else { return }
                self?.showFallback(for: invocation)
            }
        }
    }

    func dismiss() {
        task?.cancel()
        task = nil
        invocation = nil
        candidates.removeAll()
        selection = 0
        if !panel.isHidden { surface?.input.reposition() }
        panel.isHidden = true
        panel.present([], selection: 0, visibleRows: 0)
    }

    func selectionDidChange() {
        guard let invocation, let textView = surface?.textView else { return }
        if textView.selectedRanges.count != 1 || textView.selectedRange() != NSRange(location: invocation.caret, length: 0) {
            dismiss()
        }
    }

    func consume(_ event: NSEvent) -> Bool {
        guard let textView = surface?.textView, !textView.hasMarkedText() else { return false }
        let modifiers = event.modifierFlags.intersection([.shift, .control, .option, .command])
        if modifiers == .control, event.keyCode == 49 { // Control-Space, independent of keyboard layout.
            request(explicit: true)
            return true
        }
        guard invocation != nil else { return false }
        if modifiers.isEmpty, event.keyCode == 53 { // Escape also cancels a provider still in flight.
            dismiss()
            return true
        }
        guard modifiers.isEmpty, !panel.isHidden else { return false }
        switch event.keyCode {
        case 125: move(1)
        case 126: move(-1)
        case 36, 48, 76: accept(selection) // Return, Tab, numeric-keypad Enter
        default: return false
        }
        return true
    }

    func reposition() {
        guard let surface, let invocation, !candidates.isEmpty else { return }
        let textView = surface.textView
        guard canPresent, let window = surface.window else { dismiss(); return }
        let viewport = surface.convert(textView.visibleRect, from: textView)
        var room = surface.visibleRect.intersection(surface.bounds).intersection(viewport).insetBy(dx: 3, dy: 3)
        if window.isVisible, let screen = window.screen {
            room = room.intersection(surface.convert(window.convertFromScreen(screen.visibleFrame), from: nil))
        }
        let caretOnScreen = textView.firstRect(forCharacterRange: NSRange(location: invocation.caret, length: 0), actualRange: nil)
        let caret = surface.convert(window.convertFromScreen(caretOnScreen), from: nil)
        guard !room.isEmpty, room.width >= 74, caret.height > 0, viewport.intersects(caret.insetBy(dx: -1, dy: 0)) else {
            dismiss()
            return
        }
        let gap: CGFloat = 3
        let below = max(0, room.maxY - caret.maxY - gap)
        let above = max(0, caret.minY - room.minY - gap)
        let wantedRows = min(candidates.count, 7)
        let padding = 2 * CompletionPanel.margin
        let belowFits = below >= CGFloat(wantedRows) * CompletionPanel.rowHeight + padding
        let opensBelow = belowFits || below >= above
        let available = opensBelow ? below : above
        let rows = min(wantedRows, max(0, Int(floor((available - padding) / CompletionPanel.rowHeight))))
        guard rows > 0 else { dismiss(); return }
        let width = min(248, room.width)
        let height = CGFloat(rows) * CompletionPanel.rowHeight + padding
        let x = max(room.minX, min(caret.minX, room.maxX - width))
        let y = opensBelow ? caret.maxY + gap : caret.minY - gap - height
        panel.frame = NSRect(x: x, y: y, width: width, height: height)
        panel.present(candidates, selection: selection, visibleRows: rows)
        panel.isHidden = false
        surface.input.reposition()
    }

    private var canPresent: Bool {
        guard let textView = surface?.textView, let window = textView.window else { return false }
        return window.isKeyWindow && window.firstResponder === textView && !window.isMiniaturized &&
            !textView.isHiddenOrHasHiddenAncestor && !textView.visibleRect.isEmpty && !textView.hasMarkedText()
    }

    private func isCurrent(_ request: Invocation) -> Bool {
        invocation?.id == request.id && canPresent && surface?.matchesCompletionSnapshot(
            documentID: request.documentID, source: request.source, caret: request.caret) == true
    }

    private func showFallback(for request: Invocation) {
        guard isCurrent(request), let surface else { return }
        show(request.context.fallback(bindings: surface.completionBindingNames(), explicit: request.explicit, limit: limit), for: request)
    }

    private func show(_ items: [EditorCompletion], for request: Invocation) {
        guard isCurrent(request) else { return }
        let source = request.source as NSString
        var labels = Set<String>()
        candidates = []
        for item in items {
            let replacement = item.replacementRange ?? request.context.replacement
            guard !item.label.isEmpty, !item.insertionText.isEmpty,
                  Self.isValid(replacement, in: source), replacement.location <= request.caret,
                  NSMaxRange(replacement) >= request.caret, labels.insert(item.label).inserted else { continue }
            candidates.append(item)
            if candidates.count == limit { break }
        }
        task = nil
        guard !candidates.isEmpty else { dismiss(); return }
        reposition()
    }

    private func move(_ delta: Int) {
        guard !candidates.isEmpty else { return }
        selection = (selection + delta + candidates.count) % candidates.count
        reposition()
    }

    private func accept(_ index: Int) {
        guard let request = invocation, isCurrent(request), candidates.indices.contains(index), let textView = surface?.textView else {
            dismiss()
            return
        }
        let item = candidates[index]
        let replacement = item.replacementRange ?? request.context.replacement
        let inserted = item.insertionText as NSString
        dismiss()
        // Commit through AppKit, preserving the binding, syntax update, and per-document native Undo.
        textView.breakUndoCoalescing()
        textView.insertText(item.insertionText, replacementRange: replacement)
        if let selection = item.selection, Self.isValid(selection, in: inserted) {
            textView.setSelectedRange(NSRange(location: replacement.location + selection.location, length: selection.length))
        }
        textView.breakUndoCoalescing()
    }

    private static func isValid(_ range: NSRange, in source: NSString) -> Bool {
        guard range.location >= 0, range.location <= source.length, range.length >= 0,
              range.length <= source.length - range.location else { return false }
        return SourceLineMap.scalarBoundary(at: range.location, in: source) == range.location &&
            SourceLineMap.scalarBoundary(at: NSMaxRange(range), in: source) == NSMaxRange(range)
    }
}
