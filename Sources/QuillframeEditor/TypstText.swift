import Foundation

/// A 1-based position in a Typst source document. Columns count Unicode scalars, not UTF-16 code units.
public struct EditorPosition: Hashable, Sendable {
    public let line: Int
    public let column: Int

    public init(line: Int, column: Int) {
        self.line = line
        self.column = column
    }
}

/// Scrolls to a position and optionally highlights a scalar-counted range. Create a new jump to repeat it.
public struct EditorJump: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let line: Int
    public let column: Int
    public let length: Int

    public init(line: Int, column: Int = 1, length: Int = 0) {
        self.id = UUID()
        self.line = line
        self.column = column
        self.length = length
    }
}

public struct EditorDiagnostic: Hashable, Sendable {
    public enum Severity: Int, Hashable, Sendable {
        case note, warning, error
    }

    public let line: Int
    public let column: Int
    public let length: Int
    public let severity: Severity
    public let message: String

    /// Length counts Unicode scalars and may cross line boundaries.
    public init(line: Int, column: Int = 1, length: Int = 1, severity: Severity = .error, message: String = "") {
        self.line = line
        self.column = column
        self.length = length
        self.severity = severity
        self.message = message
    }
}

public struct OutlineItem: Identifiable, Hashable, Sendable {
    public let title: String
    public let level: Int
    public let line: Int
    public let column: Int
    public let length: Int
    public var id: Int { line }

    public init(title: String, level: Int, line: Int, column: Int, length: Int) {
        self.title = title
        self.level = level
        self.line = line
        self.column = column
        self.length = length
    }
}

public struct SearchHit: Identifiable, Hashable, Sendable {
    public let line: Int
    public let column: Int
    public let length: Int
    public let preview: String
    public var id: EditorPosition { EditorPosition(line: line, column: column) }

    public init(line: Int, column: Int, length: Int, preview: String) {
        self.line = line
        self.column = column
        self.length = length
        self.preview = preview
    }
}

public enum TypstText {
    /// Returns explicit markup headings, excluding heading-shaped text in comments, math, raw spans, and code.
    public static func outline(in text: String) -> [OutlineItem] {
        let units = Array(text.utf16)
        let map = SourceLineMap(units)
        var state = TypstLexer.State()
        var result: [OutlineItem] = []
        for (index, line) in map.lines.enumerated() {
            let row = units[line.start..<line.end]
            guard let heading = TypstLexer.lex(row, state: &state, collectTokens: false).heading else { continue }
            result.append(OutlineItem(
                title: String(decoding: row[(line.start + heading.title.lowerBound)..<(line.start + heading.title.upperBound)], as: UTF16.self),
                level: heading.level,
                line: index + 1,
                column: SourceLineMap.scalarCount(row.prefix(heading.marker)) + 1,
                length: SourceLineMap.scalarCount(row.dropFirst(heading.marker).prefix(heading.title.upperBound - heading.marker))
            ))
        }
        return result
    }

    /// Finds nonoverlapping literal occurrences in source order. Matching may cross a line boundary.
    public static func search(_ query: String, in text: String, caseSensitive: Bool = false, limit: Int = .max) -> [SearchHit] {
        guard !query.isEmpty, !text.isEmpty, limit > 0 else { return [] }
        let source = text as NSString
        let options: NSString.CompareOptions = caseSensitive ? [.literal] : [.literal, .caseInsensitive]
        func find(from start: Int) -> NSRange {
            source.range(of: query, options: options, range: NSRange(location: start, length: source.length - start))
        }
        var match = find(from: 0)
        guard match.location != NSNotFound, match.length > 0 else { return [] }
        let map = SourceLineMap(Array(text.utf16))
        var result: [SearchHit] = []
        // Cache the last position on a line so repeated hits on a long line don't count the same prefix again.
        var lastLine = -1
        var lastPosition = 0
        var lastColumn = 1
        var lastPreviewRange = NSRange(location: 0, length: 0)
        var lastPreview = ""
        while match.location != NSNotFound, match.length > 0 {
            let line = map.lineIndex(at: match.location)
            if line != lastLine {
                lastLine = line
                lastPosition = map.lines[line].start
                lastColumn = 1
                lastPreviewRange = NSRange(location: 0, length: 0)
            }
            lastColumn += SourceLineMap.scalarCount(in: lastPosition..<match.location, source: source)
            lastPosition = match.location
            if !NSLocationInRange(match.location, lastPreviewRange) || NSMaxRange(match) > NSMaxRange(lastPreviewRange) {
                let row = map.lines[line]
                let left = SourceLineMap.scalarBoundary(at: max(row.start, match.location - 55), in: source)
                let right = SourceLineMap.scalarBoundary(at: min(row.end, left + 165), in: source)
                lastPreviewRange = NSRange(location: left, length: right - left)
                let content = source.substring(with: lastPreviewRange).trimmingCharacters(in: .whitespaces)
                lastPreview = (left > row.start ? "…" : "") + content + (right < row.end ? "…" : "")
            }
            result.append(SearchHit(
                line: line + 1,
                column: lastColumn,
                length: SourceLineMap.scalarCount(in: match.location..<NSMaxRange(match), source: source),
                preview: lastPreview
            ))
            let start = NSMaxRange(match)
            if result.count >= limit || start == source.length { break }
            match = find(from: start)
        }
        return result
    }
}

/// UTF-16 is used only at the AppKit boundary. Line records exclude their terminator from columns.
struct SourceLineMap {
    struct Line: Equatable {
        var start: Int
        var end: Int

        var range: NSRange { NSRange(location: start, length: end - start) }
    }

    /// `range` describes the new characters, as reported by NSTextStorage.
    struct Edit {
        let range: NSRange
        let delta: Int
    }

    struct Change {
        let first: Int
        let oldSuffix: Int
        let newSuffix: Int
    }

    private(set) var lines: [Line]
    private(set) var length: Int

    init(_ units: [UInt16]) {
        lines = Self.scan(units, offset: 0)
        length = units.count
    }

    func lineIndex(at offset: Int) -> Int {
        let offset = min(max(offset, 0), length)
        var lower = 0
        var upper = lines.count
        while lower + 1 < upper {
            let middle = lower + (upper - lower) / 2
            if lines[middle].start <= offset { lower = middle } else { upper = middle }
        }
        return lower
    }

    func position(at offset: Int, in source: NSString) -> EditorPosition {
        let index = lineIndex(at: offset)
        let line = lines[index]
        let end = Self.scalarBoundary(at: min(max(offset, line.start), line.end), in: source)
        return EditorPosition(line: index + 1, column: Self.scalarCount(in: line.start..<end, source: source) + 1)
    }

    func range(line lineNumber: Int, column: Int, length count: Int, in source: NSString) -> NSRange {
        let line = lines[min(max(lineNumber, 1), lines.count) - 1]
        let start = Self.advance(from: line.start, scalars: max(column, 1) - 1, limit: line.end, source: source)
        let end = Self.advance(from: start, scalars: max(count, 0), limit: length, source: source)
        return NSRange(location: start, length: end - start)
    }

    /// Rescans the splice with one unaffected line on both sides to handle edits that split or join CRLF.
    mutating func apply(_ edit: Edit, in source: NSString) -> Change? {
        let range = edit.range
        guard range.location != NSNotFound, range.location <= length,
              range.location <= source.length, range.length <= source.length - range.location,
              length + edit.delta == source.length else { return nil }
        let oldEditedLength = range.length - edit.delta
        guard oldEditedLength >= 0, oldEditedLength <= length - range.location else { return nil }

        let first = max(lineIndex(at: range.location) - 1, 0)
        let oldSuffix = min(lineIndex(at: range.location + oldEditedLength) + 2, lines.count)
        let hasSuffix = oldSuffix < lines.count
        let start = lines[first].start
        let end = hasSuffix ? lines[oldSuffix].start + edit.delta : source.length
        guard start <= end else { return nil }
        var changed = Self.scan(source.utf16Units(in: NSRange(location: start, length: end - start)), offset: start)
        if hasSuffix {
            guard changed.last == Line(start: end, end: end) else { return nil }
            changed.removeLast()
        }
        let newSuffix = first + changed.count
        lines.replaceSubrange(first..<oldSuffix, with: changed)
        if edit.delta != 0 {
            for index in newSuffix..<lines.count {
                lines[index].start += edit.delta
                lines[index].end += edit.delta
            }
        }
        length = source.length
        return Change(first: first, oldSuffix: oldSuffix, newSuffix: newSuffix)
    }

    private static func scan(_ units: [UInt16], offset: Int) -> [Line] {
        var result: [Line] = []
        var start = 0
        var position = 0
        while position < units.count {
            let unit = units[position]
            switch unit {
            case 0x0A...0x0D, 0x0085, 0x2028, 0x2029:
                result.append(Line(start: offset + start, end: offset + position))
                position += 1
                if unit == 0x0D, position < units.count, units[position] == 0x0A { position += 1 }
                start = position
            default:
                position += 1
            }
        }
        result.append(Line(start: offset + start, end: offset + units.count))
        return result
    }

    static func scalarCount<C: Collection>(_ units: C) -> Int where C.Element == UInt16 {
        units.reduce(into: 0) { count, unit in if !isLowSurrogate(unit) { count += 1 } }
    }

    static func scalarCount(in range: Range<Int>, source: NSString) -> Int {
        var count = 0
        for index in range where !isLowSurrogate(source.character(at: index)) { count += 1 }
        return count
    }

    static func scalarBoundary(at position: Int, in source: NSString) -> Int {
        if position > 0, position < source.length, isLowSurrogate(source.character(at: position)) { return position - 1 }
        return position
    }

    private static func advance(from start: Int, scalars: Int, limit: Int, source: NSString) -> Int {
        var position = start
        var remaining = scalars
        while remaining > 0, position < limit {
            position += 1
            if position < limit, isLowSurrogate(source.character(at: position)) { position += 1 }
            remaining -= 1
        }
        return position
    }

    private static func isLowSurrogate(_ unit: UInt16) -> Bool { (0xDC00...0xDFFF).contains(unit) }
}

extension NSString {
    func utf16Units(in range: NSRange) -> [UInt16] {
        guard range.length > 0 else { return [] }
        var units = [UInt16](repeating: 0, count: range.length)
        units.withUnsafeMutableBufferPointer { buffer in
            if let base = buffer.baseAddress { getCharacters(base, range: range) }
        }
        return units
    }
}
