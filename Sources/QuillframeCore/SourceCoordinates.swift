import Foundation

/// Typst's ABI measures a column in UTF-8 bytes. The editor measures the same
/// location in Unicode scalars so that the diagnostic works after CJK/emoji.
public enum SourceCoordinates {
    public static func scalarColumn(fromUTF8 column: Int, line: Int, in source: String) -> Int {
        let target = max(1, column)
        var bytes = 1
        var scalars = 1
        for scalar in text(of: line, in: source) {
            let next = bytes + scalar.utf8.count
            if next > target { break }
            bytes = next
            scalars += 1
        }
        return scalars
    }

    public static func utf8Column(fromScalar column: Int, line: Int, in source: String) -> Int {
        byteColumn(column, in: text(of: line, in: source))
    }

    /// A blank line has no rendered glyph. While typing after a paragraph,
    /// use the end of the preceding nonblank source line in the same file.
    public static func previewAnchor(line: Int, column: Int, in source: String) -> (line: Int, column: Int) {
        var previous: (line: Int, text: String.UnicodeScalarView.SubSequence)?
        let current = text(of: line, in: source) { row, text in
            if text.contains(where: { !$0.properties.isWhitespace }) { previous = (row, text) }
        }
        if current.allSatisfy({ $0.properties.isWhitespace }), let previous {
            let bytes = previous.text.reduce(1) { $0 + $1.utf8.count }
            return (previous.line, bytes)
        }
        return (line, byteColumn(column, in: current))
    }

    private static func byteColumn(_ column: Int, in line: String.UnicodeScalarView.SubSequence) -> Int {
        var bytes = 1
        for scalar in line.prefix(max(1, column) - 1) { bytes += scalar.utf8.count }
        return bytes
    }

    private static func text(of line: Int, in source: String,
                             preceding: ((Int, String.UnicodeScalarView.SubSequence) -> Void)? = nil) -> String.UnicodeScalarView.SubSequence {
        let view = source.unicodeScalars
        var row = 1
        var start = view.startIndex
        while start < view.endIndex {
            var end = start
            while end < view.endIndex && !isNewline(view[end]) { view.formIndex(after: &end) }
            if row == line { return view[start..<end] }
            preceding?(row, view[start..<end])
            guard end < view.endIndex else { break }
            let wasReturn = view[end] == "\r"
            view.formIndex(after: &end)
            if wasReturn && end < view.endIndex && view[end] == "\n" { view.formIndex(after: &end) }
            start = end
            row += 1
        }
        return view[view.endIndex..<view.endIndex]
    }

    private static func isNewline(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0A...0x0D, 0x85, 0x2028, 0x2029: true
        default: false
        }
    }
}
