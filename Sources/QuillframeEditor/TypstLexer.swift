import Foundation

/// A tolerant, line-resumable lexer for Typst's interleaved markup, code, and math.
/// It styles incomplete source too; it intentionally does not perform compiler parsing or evaluation.
struct TypstLexer {
    enum Kind: Equatable {
        case comment, raw, string, keyword, number, call, directive, label, link, math, punctuation, heading
    }

    struct Token: Equatable {
        let kind: Kind
        let range: Range<Int>
    }

    struct Heading: Equatable {
        let level: Int
        let marker: Int
        let title: Range<Int>
    }

    struct Row: Equatable {
        var tokens: [Token] = []
        var heading: Heading?
        var bindings: [String] = []
    }

    enum CompletionScope { case markup, math, code, string, comment, raw }

    struct CompletionSite {
        let scope: CompletionScope
        let importing: Bool
    }

    enum Code: Equatable {
        case atom(first: Bool)
        case statement(importing: Bool)
        case group(close: UInt16)
    }

    enum Mode: Equatable {
        case markup(content: Bool)
        case code(Code)
        case math
    }

    struct State: Equatable {
        var modes: [Mode] = [.markup(content: false)]
        var blockCommentDepth = 0
        var rawDelimiter = 0
        var inString = false
    }

    static func lex(_ units: ArraySlice<UInt16>, state: inout State, collectTokens: Bool = true) -> Row {
        var scanner = Scanner(units, state: state, collectTokens: collectTokens)
        scanner.scan()
        state = scanner.state
        return scanner.result
    }

    static func completionSite(in units: ArraySlice<UInt16>, startingIn state: State) -> CompletionSite {
        // A sentinel disambiguates a just-typed `#` or field dot from plain markup.
        var input = Array(units)
        if input.last == 35 || input.last == 46 { input.append(97) }
        var scanner = Scanner(input[...], state: state, collectTokens: false)
        scanner.scan(finishingLine: false)
        let scope: CompletionScope
        if scanner.lineComment || scanner.state.blockCommentDepth > 0 { scope = .comment }
        else if scanner.state.rawDelimiter > 0 { scope = .raw }
        else if scanner.state.inString { scope = .string }
        else if case .code = scanner.mode { scope = .code }
        else if case .math = scanner.mode { scope = .math }
        else { scope = .markup }
        return CompletionSite(scope: scope, importing: scanner.state.modes.contains(.code(.statement(importing: true))))
    }

    enum PairingSite { case literal, string, math, markupOrCode }

    enum InputScope { case prose, code, math }
    struct InputSite {
        let pairing: PairingSite
        let scope: InputScope
    }

    static func inputSite(in units: ArraySlice<UInt16>, startingIn state: State) -> InputSite {
        var scanner = Scanner(units, state: state, collectTokens: false)
        scanner.scan(finishingLine: false)
        guard !scanner.lineComment, scanner.state.blockCommentDepth == 0, scanner.state.rawDelimiter == 0 else {
            return InputSite(pairing: .literal, scope: .prose)
        }
        let escaped = !units.reversed().prefix(while: { $0 == 92 }).count.isMultiple(of: 2)
        if scanner.state.inString { return InputSite(pairing: escaped ? .literal : .string, scope: .prose) }

        // An inline #expression ends before a dollar. In `$#x|$` the next dollar closes
        // math, but while still typing the identifier we are in a code expression.
        var surrounding = scanner.mode
        let scope: InputScope
        if case .code(.atom(first: false)) = scanner.mode, let parent = scanner.state.modes.dropLast().last {
            surrounding = parent
        }
        switch scanner.mode {
        case .math: scope = .math
        case .markup: scope = .prose
        case .code(.atom(first: false)) where [41, 93, 125, 34, 96].contains(units.last):
            scope = surrounding == .math ? .math : .prose
        case .code: scope = .code
        }
        // A backslash prevents pairing, but must not switch keyboards in the middle of an escape.
        return InputSite(pairing: escaped ? .literal : surrounding == .math ? .math : .markupOrCode, scope: scope)
    }

    private struct Scanner {
        let units: ArraySlice<UInt16>
        let start: Int
        let end: Int
        let collectTokens: Bool
        var index: Int
        var state: State
        var result = Row()
        var leading: Int
        var headingMarker: (start: Int, level: Int, afterSpace: Int)?
        var headingEnd: Int
        var lastLabel: Range<Int>?
        var lineComment = false

        init(_ units: ArraySlice<UInt16>, state: State, collectTokens: Bool) {
            self.units = units
            start = units.startIndex
            end = units.endIndex
            index = units.startIndex
            self.state = state
            self.collectTokens = collectTokens
            leading = units.startIndex
            headingEnd = units.endIndex
        }

        var mode: Mode { state.modes[state.modes.count - 1] }
        var inMarkup: Bool { if case .markup = mode { return true }; return false }
        var inSpan: Bool { state.blockCommentDepth > 0 || state.rawDelimiter > 0 || state.inString }

        mutating func scan(finishingLine: Bool = true) {
            leading = skipSpaces(from: start)
            if inMarkup, !inSpan, unit(leading) == 61 { // = heading
                let boundary = run(of: 61, from: leading)
                if isSpace(at: boundary) {
                    headingMarker = (leading, boundary - leading, skipSpaces(from: boundary))
                }
            }
            while index < end {
                let begin = index
                let c = units[index]
                let next = unit(index + 1)
                if state.blockCommentDepth > 0 {
                    blockComment(from: begin)
                } else if state.rawDelimiter > 0 {
                    raw(from: begin)
                } else if state.inString {
                    string(from: begin)
                } else if case .code(.atom(let first)) = mode, !first,
                          c != 40, c != 91, !(c == 46 && isNameStart(at: index + 1)) {
                    state.modes.removeLast()
                } else if c == 47 && next == 42 { // /* ... */
                    state.blockCommentDepth = 1
                    index += 2
                    blockComment(from: begin)
                } else if c == 47 && next == 47 { // // rest of line
                    if inMarkup { headingEnd = begin }
                    lineComment = true
                    index = end
                    token(.comment, begin)
                } else if c == 96 { // ` raw span or block
                    beginAtomIfNeeded()
                    index = run(of: c, from: index)
                    state.rawDelimiter = index - begin
                    raw(from: begin)
                } else if c == 36 { // $math$
                    beginAtomIfNeeded()
                    index += 1
                    token(.math, begin)
                    if mode == .math { state.modes.removeLast() } else { state.modes.append(.math) }
                } else {
                    switch mode {
                    case .markup(let content): markup(c, next: next, content: content)
                    case .math: math(c, next: next)
                    case .code(let code): codeToken(c, next: next, context: code)
                    }
                }
            }
            if finishingLine, !inSpan, case .code(let code) = mode {
                switch code {
                case .atom, .statement: state.modes.removeLast()
                case .group: break
                }
            }
            if let marker = headingMarker {
                var titleEnd = trimSpaces(before: headingEnd, limit: marker.afterSpace)
                if let lastLabel, lastLabel.upperBound == titleEnd {
                    titleEnd = trimSpaces(before: lastLabel.lowerBound, limit: marker.afterSpace)
                }
                if titleEnd > marker.afterSpace {
                    result.heading = Heading(level: marker.level, marker: marker.start - start,
                                             title: (marker.afterSpace - start)..<(titleEnd - start))
                    if collectTokens {
                        result.tokens.insert(Token(kind: .heading, range: (marker.afterSpace - start)..<(titleEnd - start)), at: 0)
                    }
                }
            }
        }

        mutating func markup(_ c: UInt16, next: UInt16?, content: Bool) {
            let begin = index
            switch c {
            case 35: // # embedded expression
                if startCode() { return }
            case 92: // escape or explicit line break
                escape()
                return
            case 104: // http(s)://
                if starts(with: [104, 116, 116, 112, 58, 47, 47], at: index)
                    || starts(with: [104, 116, 116, 112, 115, 58, 47, 47], at: index) {
                    link()
                    return
                }
            case 60: // <label>
                if label() { return }
            case 64: // @reference
                let ending = labelNameEnd(from: index + 1)
                if ending > index + 1 {
                    index = ending
                    token(.label, begin)
                    return
                }
            case 91 where content:
                state.modes.append(.markup(content: true))
            case 93 where content:
                state.modes.removeLast()
            case 42, 95, 126: // markup delimiters
                index += 1
                token(.punctuation, begin)
                return
            case 45, 43, 47: // list item or term
                if begin == leading && isSpace(at: index + 1) {
                    index += 1
                    token(.directive, begin)
                    return
                }
            case 61 where headingMarker?.start == index:
                index += headingMarker?.level ?? 1
                token(.directive, begin)
                return
            case 48...57 where begin == leading:
                var dot = index
                while let digit = unit(dot), isDigit(digit) { dot += 1 }
                if unit(dot) == 46 && isSpace(at: dot + 1) {
                    index = dot + 1
                    token(.directive, begin)
                    return
                }
            default:
                break
            }
            index += scalarWidth(at: index)
        }

        mutating func math(_ c: UInt16, next: UInt16?) {
            let begin = index
            switch c {
            case 35 where startCode(): return
            case 92: escape(); return
            case 34:
                state.inString = true
                index += 1
                string(from: begin)
                return
            default:
                index += scalarWidth(at: index)
                token(.math, begin)
            }
        }

        mutating func codeToken(_ c: UInt16, next: UInt16?, context: Code) {
            let begin = index
            if case .group(let close) = context, c == close {
                state.modes.removeLast()
                index += 1
                token(.punctuation, begin)
                return
            }
            if case .statement = context {
                if c == 59 { // A semicolon exits embedded statement mode.
                    state.modes.removeLast()
                    index += 1
                    token(.punctuation, begin)
                    return
                }
                if c == 93, state.modes.count > 1, state.modes[state.modes.count - 2] == .markup(content: true) {
                    state.modes.removeLast()
                    return
                }
            }
            if c == 46, case .atom(first: false) = context {
                // A field access consumes its identifier in the same embedded expression.
                index = nameEnd(from: index + 1)
                token(.call, begin, to: begin + 1)
                if unit(index) == 40 || unit(index) == 91 { token(.call, begin + 1) }
                return
            }
            beginAtomIfNeeded()
            switch c {
            case 40, 123: // ( ) or { }
                state.modes.append(.code(.group(close: c == 40 ? 41 : 125)))
                index += 1
                token(.punctuation, begin)
            case 91: // code content block
                state.modes.append(.markup(content: true))
                index += 1
                token(.punctuation, begin)
            case 34:
                state.inString = true
                index += 1
                string(from: begin)
            case 48...57:
                index = numberEnd(from: index)
                token(.number, begin)
            case 60 where label(): return
            default:
                if isNameStart(at: index) {
                    index = nameEnd(from: index)
                    if index - begin <= 12, Self.keywords.contains(String(decoding: units[begin..<index], as: UTF16.self)) {
                        token(.keyword, begin)
                    } else if unit(index) == 40 || unit(index) == 91 {
                        token(.call, begin)
                    }
                } else {
                    index += scalarWidth(at: index)
                    switch c {
                    case 33, 37, 42, 43, 44, 45, 46, 47, 58, 59, 60, 61, 62, 124:
                        token(.punctuation, begin)
                    default:
                        break
                    }
                }
            }
        }

        mutating func startCode() -> Bool {
            let next = index + 1
            guard let c = unit(next), isNameStart(at: next) || isDigit(c) || [34, 40, 91, 123, 96].contains(c) else { return false }
            let begin = index
            index += 1
            let keywordEnd = isNameStart(at: next) ? nameEnd(from: next) : next
            let name = keywordEnd > next && keywordEnd - next <= 8
                ? String(decoding: units[next..<keywordEnd], as: UTF16.self) : ""
            state.modes.append(.code(Self.statements.contains(name)
                                     ? .statement(importing: name == "import" || name == "include") : .atom(first: true)))
            if collectTokens, name == "let" { recordBinding(after: keywordEnd) }
            token(.directive, begin)
            return true
        }

        mutating func recordBinding(after keywordEnd: Int) {
            let nameStart = skipSpaces(from: keywordEnd)
            guard nameStart > keywordEnd, isNameStart(at: nameStart) else { return }
            let nameEnd = nameEnd(from: nameStart)
            let separator = unit(skipSpaces(from: nameEnd))
            guard separator == 61 || separator == 40 else { return }
            result.bindings.append(String(decoding: units[nameStart..<nameEnd], as: UTF16.self))
        }

        mutating func beginAtomIfNeeded() {
            if case .code(.atom(first: true)) = mode {
                state.modes[state.modes.count - 1] = .code(.atom(first: false))
            }
        }

        mutating func blockComment(from begin: Int) {
            while index < end {
                let c = units[index]
                let next = unit(index + 1)
                if c == 47 && next == 42 {
                    state.blockCommentDepth += 1
                    index += 2
                } else if c == 42 && next == 47 {
                    state.blockCommentDepth -= 1
                    index += 2
                    if state.blockCommentDepth == 0 { break }
                } else {
                    index += 1
                }
            }
            token(.comment, begin)
        }

        mutating func raw(from begin: Int) {
            while index < end {
                if units[index] == 96 {
                    let next = run(of: 96, from: index)
                    let isClose = next - index == state.rawDelimiter
                    index = next
                    if isClose { state.rawDelimiter = 0; break }
                } else {
                    index += 1
                }
            }
            token(.raw, begin)
        }

        mutating func string(from begin: Int) {
            while index < end {
                let c = units[index]
                index += 1
                if c == 92, index < end {
                    index += scalarWidth(at: index)
                } else if c == 34 {
                    state.inString = false
                    break
                }
            }
            token(.string, begin)
        }

        mutating func escape() {
            let begin = index
            index += 1
            if unit(index) == 117, unit(index + 1) == 123 { // \u{...}
                var scan = index + 2
                while let c = unit(scan), isDigit(c) || (65...70).contains(c) || (97...102).contains(c) { scan += 1 }
                if unit(scan) == 125, scan > index + 2 { index = scan + 1 }
            } else if index < end, !isSpace(at: index) {
                index += scalarWidth(at: index)
            }
            token(.directive, begin)
        }

        mutating func label() -> Bool {
            let begin = index
            let closing = labelNameEnd(from: begin + 1)
            guard closing > begin + 1, unit(closing) == 62 else { return false }
            index = closing + 1
            if inMarkup { lastLabel = begin..<index }
            token(.label, begin)
            return true
        }

        mutating func link() {
            let begin = index
            // Consume the scheme before allowing a line-comment delimiter to interrupt the URL.
            index += unit(index + 4) == 58 ? 7 : 8
            let domain = index
            var parens = 0
            while let c = unit(index), !isSpace(at: index) {
                if c == 34 || c == 60 || c == 62 || c == 93 || c == 96 || c == 36 { break }
                if c == 40 { parens += 1 }
                if c == 41 {
                    if parens == 0 { break }
                    parens -= 1
                }
                index += scalarWidth(at: index)
            }
            while index > domain, [44, 46, 58, 59, 63, 33].contains(units[index - 1]) { index -= 1 }
            token(.link, begin)
        }

        func numberEnd(from beginning: Int) -> Int {
            var i = beginning
            if unit(i) == 48, let base = unit(i + 1), [98, 111, 120].contains(base) {
                i += 2
                while let c = unit(i), c == 95 ||
                    (base == 98 && (48...49).contains(c)) ||
                    (base == 111 && (48...55).contains(c)) ||
                    (base == 120 && (isDigit(c) || (65...70).contains(c) || (97...102).contains(c))) { i += 1 }
                return i
            }
            while let c = unit(i), isDigit(c) || c == 95 { i += 1 }
            if unit(i) == 46, let after = unit(i + 1), isDigit(after) {
                i += 1
                while let c = unit(i), isDigit(c) || c == 95 { i += 1 }
            }
            if let exp = unit(i), exp == 69 || exp == 101 {
                var after = i + 1
                if let sign = unit(after), sign == 43 || sign == 45 { after += 1 }
                let digits = after
                while let c = unit(after), isDigit(c) || c == 95 { after += 1 }
                if after > digits { i = after }
            }
            if unit(i) == 37 { return i + 1 }
            let name = nameEnd(from: i)
            if name > i, name - i <= 3, Self.units.contains(String(decoding: units[i..<name], as: UTF16.self)) { return name }
            return i
        }

        mutating func token(_ kind: Kind, _ lower: Int, to upper: Int? = nil) {
            guard collectTokens else { return }
            let upper = upper ?? index
            guard upper > lower else { return }
            let range = (lower - start)..<(upper - start)
            if let last = result.tokens.last, last.kind == kind, last.range.upperBound == range.lowerBound {
                result.tokens[result.tokens.count - 1] = Token(kind: kind, range: last.range.lowerBound..<range.upperBound)
            } else {
                result.tokens.append(Token(kind: kind, range: range))
            }
        }

        func unit(_ i: Int) -> UInt16? { i < end ? units[i] : nil }
        func isDigit(_ c: UInt16) -> Bool { (48...57).contains(c) }
        func starts(with pattern: [UInt16], at i: Int) -> Bool {
            i + pattern.count <= end && units[i..<(i + pattern.count)].elementsEqual(pattern)
        }

        func isSpace(at i: Int) -> Bool {
            guard let c = unit(i) else { return false }
            if c <= 32 { return c == 32 || c == 9 }
            return c >= 127 && (Unicode.Scalar(c)?.properties.isWhitespace ?? false)
        }

        func skipSpaces(from i: Int) -> Int {
            var i = i
            while isSpace(at: i) { i += 1 }
            return i
        }

        func trimSpaces(before i: Int, limit: Int) -> Int {
            var i = i
            while i > limit && isSpace(at: i - 1) { i -= 1 }
            return i
        }

        func run(of c: UInt16, from i: Int) -> Int {
            var i = i
            while unit(i) == c { i += 1 }
            return i
        }

        func isNameStart(at i: Int) -> Bool {
            guard let c = unit(i) else { return false }
            switch c {
            case 65...90, 95, 97...122: return true
            case 0...127: return false
            default: return scalar(at: i)?.properties.isXIDStart ?? false
            }
        }

        func isNameContinue(at i: Int) -> Bool {
            guard let c = unit(i) else { return false }
            switch c {
            case 45, 48...57, 65...90, 95, 97...122: return true
            case 0...127: return false
            default: return scalar(at: i)?.properties.isXIDContinue ?? false
            }
        }

        func nameEnd(from i: Int) -> Int {
            var i = i
            while isNameContinue(at: i) { i += scalarWidth(at: i) }
            return i
        }

        func labelNameEnd(from i: Int) -> Int {
            var i = i
            while isNameContinue(at: i) || unit(i) == 46 || unit(i) == 58 { i += scalarWidth(at: i) }
            return i
        }

        func scalarWidth(at i: Int) -> Int {
            guard let first = unit(i), (0xD800...0xDBFF).contains(first),
                  let second = unit(i + 1), (0xDC00...0xDFFF).contains(second) else { return 1 }
            return 2
        }

        func scalar(at i: Int) -> Unicode.Scalar? {
            guard let first = unit(i) else { return nil }
            if scalarWidth(at: i) == 2 {
                let high = (UInt32(first) - 0xD800) << 10
                let low = UInt32(units[i + 1]) - 0xDC00
                return Unicode.Scalar(0x10000 + high + low)
            }
            return Unicode.Scalar(first)
        }

        static let keywords: Set<String> = [
            "and", "as", "auto", "break", "context", "continue", "else", "false", "for", "if", "import", "in",
            "include", "let", "none", "not", "or", "return", "set", "show", "true", "while"
        ]
        static let statements: Set<String> = ["context", "for", "if", "import", "include", "let", "return", "set", "show", "while"]
        static let units: Set<String> = ["pt", "mm", "cm", "in", "deg", "rad", "em", "fr"]
    }
}
