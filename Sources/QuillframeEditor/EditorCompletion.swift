import Foundation

/// A snapshot of the Typst source and caret when completion was requested.
public struct EditorCompletionRequest: Sendable {
    public let documentID: UUID
    public let source: String
    /// One-based line and Unicode scalar column.
    public let position: EditorPosition
    /// Zero-based UTF-8 byte offset into `source`.
    public let utf8Offset: Int
    public let prefix: String
    /// True for a manual invocation (Control-Space), false for suggestions while typing.
    public let explicit: Bool
}

/// A completion inserts literal text. Convert any snippet syntax before returning the item.
public struct EditorCompletion: Hashable, Sendable {
    public let label: String
    public let insertionText: String
    public let detail: String?
    /// UTF-16 range in the request's source. Nil replaces the identifier at the caret.
    public let replacementRange: NSRange?
    /// Optional UTF-16 selection relative to the inserted text. Nil leaves the caret after it.
    public let selection: NSRange?

    public init(label: String, insertionText: String? = nil, detail: String? = nil,
                replacementRange: NSRange? = nil, selection: NSRange? = nil) {
        self.label = label
        self.insertionText = insertionText ?? label
        self.detail = detail
        self.replacementRange = replacementRange
        self.selection = selection
    }
}

public typealias EditorCompletionProvider = @Sendable (EditorCompletionRequest) async throws -> [EditorCompletion]

struct TypstCompletionContext {
    let prefix: String
    let replacement: NSRange
    private enum Vocabulary { case code, math }
    private let vocabulary: Vocabulary?

    /// The lexer distinguishes markup from embedded code, equations, and their quoted/comment regions.
    init?(source: NSString, line: SourceLineMap.Line, caret: Int, incoming: TypstLexer.State, explicit: Bool) {
        guard caret >= line.start, caret <= line.end else { return nil }
        let units = source.utf16Units(in: line.range)
        let end = caret - line.start
        let lexical = TypstLexer.completionSite(in: units[..<end], startingIn: incoming)
        guard lexical.scope != .comment, lexical.scope != .raw else { return nil }

        let inMath = lexical.scope == .math
        let activeExpression = inMath || lexical.scope == .code
        let isStart: (Unicode.Scalar) -> Bool = inMath ? { $0.properties.isXIDStart } : Self.isNameStart
        let isContinue: (Unicode.Scalar) -> Bool = inMath ? { $0 != "_" && $0.properties.isXIDContinue } : Self.isNameContinue
        var start = end
        while start > 0 {
            var previous = start - 1
            if (0xDC00...0xDFFF).contains(units[previous]), previous > 0 { previous -= 1 }
            guard let (scalar, _) = Self.scalar(at: previous, in: units), isContinue(scalar) else { break }
            start = previous
        }
        // In equations, a number before an identifier is a separate math atom (`2pi`).
        if inMath {
            while start < end, let (scalar, width) = Self.scalar(at: start, in: units), !isStart(scalar) { start += width }
        }
        var finish = end
        if start < end, let (first, _) = Self.scalar(at: start, in: units), isStart(first), activeExpression {
            while let (scalar, width) = Self.scalar(at: finish, in: units), isContinue(scalar) { finish += width }
        } else {
            start = end
        }
        let previous = start > 0 ? units[start - 1] : nil
        let last = end > 0 ? units[end - 1] : nil
        var nonWhitespace = end
        while nonWhitespace > 0, units[nonWhitespace - 1] == 32 || units[nonWhitespace - 1] == 9 { nonWhitespace -= 1 }
        let precedingToken = nonWhitespace > 0 ? units[nonWhitespace - 1] : nil

        if lexical.scope == .string {
            guard lexical.importing else { return nil }
        } else if activeExpression {
            if start == end && !explicit && !lexical.importing {
                guard let precedingToken else { return nil }
                let codeBoundary: [UInt16] = [35, 40, 44, 46, 58, 61, 123] // # ( , . : = {
                let mathBoundary: [UInt16] = [38, 47, 59, 91, 94, 95] // & / ; [ ^ _
                guard codeBoundary.contains(precedingToken) || (inMath && mathBoundary.contains(precedingToken)) else { return nil }
                // Spaces after a `#` or field dot are outside those expressions.
                if (precedingToken == 35 || precedingToken == 46) && last != precedingToken { return nil }
            }
        } else {
            // Do not automatically suggest in regular markup.
            guard explicit else { return nil }
        }

        prefix = String(decoding: units[start..<end], as: UTF16.self)
        replacement = NSRange(location: line.start + start, length: finish - start)
        vocabulary = activeExpression && previous != 46 && last != 46 && !lexical.importing ? (inMath ? .math : .code) : nil
    }

    private static func scalar(at index: Int, in units: [UInt16]) -> (Unicode.Scalar, Int)? {
        guard index < units.count else { return nil }
        let first = units[index]
        if (0xD800...0xDBFF).contains(first), index + 1 < units.count, (0xDC00...0xDFFF).contains(units[index + 1]) {
            let codepoint = 0x10000 + (UInt32(first) - 0xD800) * 0x400 + UInt32(units[index + 1]) - 0xDC00
            return Unicode.Scalar(codepoint).map { ($0, 2) }
        }
        return Unicode.Scalar(first).map { ($0, 1) }
    }

    static func isNameStart(_ scalar: Unicode.Scalar) -> Bool { scalar == "_" || scalar.properties.isXIDStart }
    static func isNameContinue(_ scalar: Unicode.Scalar) -> Bool { scalar == "-" || scalar == "_" || scalar.properties.isXIDContinue }

    static func canTriggerAfterTyping(_ text: String) -> Bool {
        guard let last = text.unicodeScalars.last, !text.contains(where: \.isNewline) else { return false }
        return isNameContinue(last) || "#.,(:= {\"/@;[^&".unicodeScalars.contains(last)
    }

    static let builtins = """
        align text set show let import include if for context page heading par block box grid table list enum terms
        image link figure caption label ref cite bibliography quote raw emph strong underline strike highlight smallcaps
        math sym emoji line rect square circle ellipse polygon path curve repeat move rotate scale hide place stack columns
        pagebreak colbreak linebreak h v pad inset layout measure numbering counter state locate here query selector style
        rgb luma cmyk gradient range array dictionary str int float bool length angle ratio color content datetime duration
        type repr assert panic eval read csv json yaml toml xml regex calc left center right top bottom auto none true false
        while return break continue as in and or not else
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    // A compact subset of Typst's math scope, kept separate from global code names.
    private static let mathNames = """
        abs accent alef alpha arrow attach bar bb beta binom bold cal cancel cases chi circle cos cot
        delta display dot downarrow ell epsilon eq eta exp forall frac frak gamma hat infinity inline int
        italic lambda leq lim limits ln log lr mat max mid min mono mu nabla neq norm nu omega overbrace
        overline partial phi pi primes prod psi quad rho root round sans scr script scripts serif sigma sin
        sqrt stretch sum tan tau theta thin tilde times underbrace underline upright upsilon vec wide xi zeta
        """.split(whereSeparator: \.isWhitespace).map(String.init)

    func fallback(bindings: [String], explicit: Bool, limit: Int) -> [EditorCompletion] {
        guard let vocabulary, explicit || !prefix.isEmpty else { return [] }
        let names = vocabulary == .math ? Self.mathNames : Self.builtins
        var seen = Set<String>()
        var results: [EditorCompletion] = []
        for (names, detail) in [(bindings, "Document binding"), (names, vocabulary == .math ? "Typst math" : "Typst")] {
            for name in names where name.hasPrefix(prefix) && name != prefix && seen.insert(name).inserted {
                results.append(EditorCompletion(label: name, detail: detail))
                if results.count == limit { return results }
            }
        }
        return results
    }
}
