import Foundation

/// Retains outgoing lexical states, not source or rendered attributes. After a splice, relexes
/// only through the first unchanged line with the same incoming state (including multiline spans).
struct IncrementalSyntax {
    struct Span {
        let kind: TypstLexer.Kind
        let range: NSRange
    }

    struct Paint {
        let range: NSRange
        let spans: [Span]
    }

    private(set) var map = SourceLineMap([])
    private var states: [TypstLexer.State] = [TypstLexer.State()]
    private var bindingCounts: [String: Int] = [:]
    private var bindingsByLine: [[String]] = [[]]
    private var sortedBindings: [String]?

    func completionContext(in source: NSString, at caret: Int, explicit: Bool) -> TypstCompletionContext? {
        let lineIndex = map.lineIndex(at: caret)
        return TypstCompletionContext(source: source, line: map.lines[lineIndex], caret: caret,
                                     incoming: lineIndex == 0 ? .init() : states[lineIndex - 1], explicit: explicit)
    }

    func inputSite(in source: NSString, at caret: Int) -> TypstLexer.InputSite? {
        let lineIndex = map.lineIndex(at: caret)
        let line = map.lines[lineIndex]
        guard map.length == source.length, caret >= line.start, caret <= line.end else { return nil }
        var units = source.utf16Units(in: NSRange(location: line.start, length: caret - line.start))
        // As with completion, recognize a newly started directive before its first letter.
        // An escaped #, a URL fragment or a # followed by whitespace isn't a directive.
        if units.last == 35, caret == line.end { units.append(97) }
        return TypstLexer.inputSite(in: units[...], startingIn: lineIndex == 0 ? .init() : states[lineIndex - 1])
    }

    mutating func bindingNames() -> [String] {
        if sortedBindings == nil { sortedBindings = bindingCounts.keys.sorted() }
        return sortedBindings ?? []
    }

    mutating func reset(in source: NSString) -> Paint {
        let units = source.utf16Units(in: NSRange(location: 0, length: source.length))
        map = SourceLineMap(units)
        states.removeAll(keepingCapacity: true)
        states.reserveCapacity(map.lines.count)
        bindingsByLine.removeAll(keepingCapacity: true)
        bindingCounts.removeAll(keepingCapacity: true)
        sortedBindings = nil
        var state = TypstLexer.State()
        var spans: [Span] = []
        for line in map.lines {
            let row = TypstLexer.lex(units[line.start..<line.end], state: &state)
            Self.append(row.tokens, at: line.start, to: &spans)
            states.append(state)
            bindingsByLine.append(row.bindings)
            for name in row.bindings { bindingCounts[name, default: 0] += 1 }
        }
        return Paint(range: NSRange(location: 0, length: source.length), spans: spans)
    }

    mutating func update(_ edit: SourceLineMap.Edit?, in source: NSString) -> Paint {
        guard let edit, let change = map.apply(edit, in: source) else { return reset(in: source) }
        var state = change.first == 0 ? TypstLexer.State() : states[change.first - 1]
        var updatedStates: [TypstLexer.State] = []
        var updatedBindings: [[String]] = []
        var spans: [Span] = []
        var next = change.first
        while next < map.lines.count {
            if next >= change.newSuffix {
                let old = change.oldSuffix + (next - change.newSuffix)
                let oldIncoming = old == 0 ? TypstLexer.State() : states[old - 1]
                if oldIncoming == state { break }
            }
            let line = map.lines[next]
            let units = source.utf16Units(in: line.range)
            let row = TypstLexer.lex(units[...], state: &state)
            Self.append(row.tokens, at: line.start, to: &spans)
            updatedStates.append(state)
            updatedBindings.append(row.bindings)
            next += 1
        }
        let oldEnd = change.oldSuffix + max(0, next - change.newSuffix)
        let replaced = change.first..<oldEnd
        states.replaceSubrange(replaced, with: updatedStates)
        for row in bindingsByLine[replaced] where !row.isEmpty {
            sortedBindings = nil
            for name in row {
                let remaining = (bindingCounts[name] ?? 1) - 1
                bindingCounts[name] = remaining == 0 ? nil : remaining
            }
        }
        for row in updatedBindings where !row.isEmpty {
            sortedBindings = nil
            for name in row { bindingCounts[name, default: 0] += 1 }
        }
        bindingsByLine.replaceSubrange(replaced, with: updatedBindings)
        let start = map.lines[change.first].start
        let end = next < map.lines.count ? map.lines[next].start : map.length
        return Paint(range: NSRange(location: start, length: end - start), spans: spans)
    }

    private static func append(_ tokens: [TypstLexer.Token], at start: Int, to spans: inout [Span]) {
        for token in tokens {
            spans.append(Span(kind: token.kind, range: NSRange(location: start + token.range.lowerBound, length: token.range.count)))
        }
    }
}
