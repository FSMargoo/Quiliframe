import Foundation

/// A completion query against a project snapshot, including unsaved overlays.
public struct CompletionRequest: Encodable, Sendable {
    public let root: String?
    public let entry: String
    public let overlays: [String: String]
    public let path: String
    /// Zero-based UTF-8 byte offset in `path`, not in `entry`.
    public let cursorByte: Int
    public let explicit: Bool

    public init(root: String?, entry: String, overlays: [String: String], path: String,
                cursorByte: Int, explicit: Bool = false) {
        self.root = root
        self.entry = entry
        self.overlays = overlays
        self.path = path
        self.cursorByte = cursorByte
        self.explicit = explicit
    }

    /// Converts a text view's caret offset, rejecting positions inside a surrogate pair.
    public static func cursorByte(atUTF16Offset offset: Int, in snapshot: String) -> Int? {
        let utf16 = snapshot.utf16
        let utf8 = snapshot.utf8
        guard offset >= 0,
              let position = utf16.index(utf16.startIndex, offsetBy: offset, limitedBy: utf16.endIndex),
              let byte = position.samePosition(in: utf8) else { return nil }
        return utf8.distance(from: utf8.startIndex, to: byte)
    }

    private enum CodingKeys: CodingKey { case root, entry, overlays, allowNetwork, path, cursorByte, explicit }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(root, forKey: .root)
        try values.encode(entry, forKey: .entry)
        try values.encode(overlays, forKey: .overlays)
        try values.encode(false, forKey: .allowNetwork)
        try values.encode(path, forKey: .path)
        try values.encode(cursorByte, forKey: .cursorByte)
        try values.encode(explicit, forKey: .explicit)
    }
}

public struct CompletionResponse: Decodable, Sendable, Equatable {
    public let replaceStartByte: Int
    public let replaceEndByte: Int
    public let items: [CompletionItem]

    public init(replaceStartByte: Int, replaceEndByte: Int, items: [CompletionItem]) {
        self.replaceStartByte = replaceStartByte
        self.replaceEndByte = replaceEndByte
        self.items = items
    }

    /// Converts the engine's half-open UTF-8 span for this exact request snapshot.
    public func replacementRange(in snapshot: String) -> NSRange? {
        let utf8 = snapshot.utf8
        let utf16 = snapshot.utf16
        guard replaceStartByte >= 0, replaceEndByte >= replaceStartByte,
              let start = utf8.index(utf8.startIndex, offsetBy: replaceStartByte, limitedBy: utf8.endIndex),
              let end = utf8.index(start, offsetBy: replaceEndByte - replaceStartByte, limitedBy: utf8.endIndex),
              let utf16Start = start.samePosition(in: utf16),
              let utf16End = end.samePosition(in: utf16) else { return nil }
        return NSRange(location: utf16.distance(from: utf16.startIndex, to: utf16Start),
                       length: utf16.distance(from: utf16Start, to: utf16End))
    }
}

public struct CompletionItem: Decodable, Sendable, Equatable {
    public let label: String
    public let apply: String?
    public let kind: String
    public let detail: String?

    public init(label: String, apply: String? = nil, kind: String, detail: String? = nil) {
        self.label = label
        self.apply = apply
        self.kind = kind
        self.detail = detail
    }

    public var insertion: CompletionInsertion {
        let text = apply ?? label
        guard apply != nil, text.contains("${") else { return CompletionInsertion(literal: text) }
        // Non-identifier dictionary keys are inserted as `at("key")`, not snippets.
        if text == "at(\"\(label)\")" { return CompletionInsertion(literal: text) }
        switch kind {
        case "path", "package", "label", "font":
            // Typst inserts these user-provided names verbatim; a filename can contain `${...}`.
            return CompletionInsertion(literal: text)
        default:
            return CompletionInsertion(snippet: text)
        }
    }
}

public struct CompletionInsertion: Sendable, Equatable {
    public let text: String
    /// The first placeholder (or caret at the end), relative to `text` in UTF-16 units.
    public let selection: NSRange

    fileprivate init(literal: String) {
        text = literal
        selection = NSRange(location: literal.utf16.count, length: 0)
    }

    private static let placeholder = try! NSRegularExpression(pattern: #"\$\{([^{}]*)\}"#)

    fileprivate init(snippet: String) {
        let source = snippet as NSString
        var plain = ""
        var first: NSRange?
        var sourceOffset = 0
        var outputOffset = 0
        for match in Self.placeholder.matches(in: snippet, range: NSRange(location: 0, length: source.length)) {
            let prefix = NSRange(location: sourceOffset, length: match.range.location - sourceOffset)
            plain += source.substring(with: prefix)
            outputOffset += prefix.length

            let placeholder = source.substring(with: match.range(at: 1))
            let parts = placeholder.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            let numbered = parts.first.map { !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } } ?? false
            let value = numbered ? (parts.count == 2 ? String(parts[1]) : "") : placeholder
            let length = value.utf16.count
            if first == nil { first = NSRange(location: outputOffset, length: length) }
            plain += value
            outputOffset += length
            sourceOffset = NSMaxRange(match.range)
        }
        plain += source.substring(from: sourceOffset)
        text = plain
        selection = first ?? NSRange(location: plain.utf16.count, length: 0)
    }
}
