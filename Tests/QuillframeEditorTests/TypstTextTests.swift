import Foundation
import Testing
@testable import QuillframeEditor

struct TypstTextTests {
    @Test
    func testOutlineExcludesNonMarkupAndKeepsLiteralTitles() {
        let source = #"""
        = Start <intro> // comment
        /* outer
         /* nested */
         == not a heading
        */
        ````typst
        === also raw
        ```
        = still raw
        ````
        $
        = math, not an outline item
        $
        #let code = {
          == invalid code, not markup
        }
        #box[
          == In *content* <anchored>
        ]
        \= Escaped
        =====NoSpace
        = Visit https://example.com/about // real comment
        """#
        let headings = TypstText.outline(in: source)
        #expect(headings.map(\.title) == ["Start", "In *content*", "Visit https://example.com/about"])
        #expect(headings.map(\.level) == [1, 2, 1])
        #expect(headings.map(\.line) == [1, 18, 22])
        #expect(headings.map(\.column) == [1, 3, 1])
        #expect(headings.map(\.length) == [7, 15, 33])
    }

    @Test
    func testSearchUsesOneBasedUnicodeScalarCoordinates() {
        let text = "🙂e\u{301} KEY / key\r\n基 Key🔖\nkey"
        let hits = TypstText.search("key", in: text)
        #expect(hits.map(\.line) == [1, 1, 2, 3])
        #expect(hits.map(\.column) == [5, 11, 3, 1])
        #expect(hits.map(\.length) == [3, 3, 3, 3])
        #expect(hits[0].preview == "🙂e\u{301} KEY / key")
        #expect(TypstText.search("key", in: text, caseSensitive: true).map(\.line) == [1, 3])
        let boundary = TypstText.search("key\r\n基", in: text, caseSensitive: true)
        #expect(boundary == [SearchHit(line: 1, column: 11, length: 6, preview: "🙂e\u{301} KEY / key")])
        #expect(TypstText.search("🙂e\u{301}", in: text, caseSensitive: true).first?.length == 3)
        #expect(TypstText.search("", in: text).isEmpty)
        #expect(TypstText.search("aa", in: "aaaaa").map(\.column) == [1, 3])
        #expect(TypstText.search("aa", in: "aaaaa", limit: 1).map(\.column) == [1])
        #expect(TypstText.search("aa", in: "aaaaa", limit: 0).isEmpty)
    }

    @Test
    func testSearchPreviewRemainsBoundedAndContainsMatchContext() {
        let text = String(repeating: "🙂", count: 100) + " here " + String(repeating: "界", count: 300)
        let hit = TypstText.search("here", in: text).first
        #expect(hit?.column == 102)
        #expect(hit?.preview.hasPrefix("…") == true)
        #expect(hit?.preview.hasSuffix("…") == true)
        #expect(hit?.preview.contains("here") == true)
        #expect(!(hit?.preview.contains("\u{FFFD}") == true))
    }

    @Test
    func testLineMapRoundTripsScalarPositionsAndClampsOutliers() {
        let text = "🙂e\u{301}\r\n界\u{2028}last\n"
        let source = text as NSString
        let map = SourceLineMap(Array(text.utf16))
        #expect(map.lines.count == 4)
        #expect(map.position(at: 2, in: source) == EditorPosition(line: 1, column: 2))
        #expect(map.position(at: 1, in: source) == EditorPosition(line: 1, column: 1))
        #expect(map.position(at: 5, in: source) == EditorPosition(line: 1, column: 4))
        #expect(map.position(at: 6, in: source) == EditorPosition(line: 2, column: 1))
        #expect(map.range(line: 1, column: 1, length: 1, in: source) == NSRange(location: 0, length: 2))
        #expect(map.range(line: 1, column: 3, length: 1, in: source) == NSRange(location: 3, length: 1))
        #expect(map.range(line: -8, column: Int.max, length: 0, in: source) == NSRange(location: 4, length: 0))
        #expect(map.range(line: Int.max, column: 20, length: Int.max, in: source) == NSRange(location: source.length, length: 0))
    }

    @Test
    func testLexerRetainsDistinctCodeAndMarkupTokensAndNestedComments() {
        let text = #"#let f = (β) => [Text #calc.sqrt(12pt) $x_1$ `#literal` <my:label>] // tip"#
        let units = Array(text.utf16)
        var state = TypstLexer.State()
        let tokens = TypstLexer.lex(units[...], state: &state).tokens.map { ($0.kind, String(decoding: units[$0.range], as: UTF16.self)) }
        #expect(tokens.contains { $0.0 == .keyword && $0.1 == "let" })
        #expect(tokens.contains { $0.0 == .call && $0.1.contains("sqrt") })
        #expect(tokens.contains { $0.0 == .number && $0.1 == "12pt" })
        #expect(tokens.contains { $0.0 == .math && $0.1 == "$x_1$" })
        #expect(tokens.contains { $0.0 == .raw && $0.1 == "`#literal`" })
        #expect(tokens.contains { $0.0 == .label && $0.1 == "<my:label>" })
        #expect(tokens.last?.1 == "// tip")
        #expect(state == TypstLexer.State())

        func scan(_ row: String) -> TypstLexer.Row { TypstLexer.lex(Array(row.utf16)[...], state: &state) }
        _ = scan("/* outer /* inner")
        #expect(state.blockCommentDepth == 2)
        let mixed = scan("inner */ outer */ #\"escaped \\\" /* quote\"")
        #expect(mixed.tokens.map(\.kind) == [.comment, .directive, .string])
        #expect(state == TypstLexer.State())
    }

    @Test
    func testIncrementalLexingAndLineSplicesAgreeWithFullPass() {
        var text = "= A\r\n#let font = \"Menlo\"\n```typ\nraw\n```\n= Z\n"
        var cache = IncrementalSyntax()
        var painted = colors(for: cache.reset(in: text as NSString), length: (text as NSString).length)
        var rng: UInt64 = 68
        func random(_ limit: Int) -> Int {
            rng = 2862933555777941757 &* rng &+ 3037000493
            return Int((rng >> 32) % UInt64(limit))
        }
        let replacements = ["", "🙂", "= Title", "\n", "\r", "\r\n", "/*", "*/", "```", "$", "#link(", ")", "[", "]", "\"", "text", "\u{2028}"]
        for iteration in 0..<450 {
            let source = text as NSString
            let offsets = (0...source.length).filter { SourceLineMap.scalarBoundary(at: $0, in: source) == $0 }
            let lower = random(offsets.count)
            let upper = min(lower + random(6), offsets.count - 1)
            let old = NSRange(location: offsets[lower], length: offsets[upper] - offsets[lower])
            let replacement = replacements[random(replacements.count)]
            let inserted = (replacement as NSString).length
            text = source.replacingCharacters(in: old, with: replacement)
            painted.replaceSubrange(old.location..<NSMaxRange(old), with: Array(repeating: nil, count: inserted))
            let edit = SourceLineMap.Edit(range: NSRange(location: old.location, length: inserted), delta: inserted - old.length)
            let paint = cache.update(edit, in: text as NSString)
            var full = IncrementalSyntax()
            let expected = full.reset(in: text as NSString)
            apply(paint, to: &painted)
            #expect(cache.map.lines == full.map.lines, "line splice \(iteration)")
            #expect(painted == colors(for: expected, length: painted.count), "color splice \(iteration)")
        }
    }

    @Test
    func testOrdinaryTypingOnlyRepaintsNearbyLines() {
        let text = String(repeating: "#let x = 1\n", count: 5_000)
        var cache = IncrementalSyntax()
        _ = cache.reset(in: text as NSString)
        let edit = SourceLineMap.Edit(range: NSRange(location: 10, length: 1), delta: 1)
        let updated = (text as NSString).replacingCharacters(in: NSRange(location: 10, length: 0), with: "0")
        let paint = cache.update(edit, in: updated as NSString)
        #expect(paint.range.length < 100)
        #expect(cache.map.lines.count == 5_001)
    }

    private func colors(for paint: IncrementalSyntax.Paint, length: Int) -> [TypstLexer.Kind?] {
        var colors = [TypstLexer.Kind?](repeating: nil, count: length)
        apply(paint, to: &colors)
        return colors
    }

    private func apply(_ paint: IncrementalSyntax.Paint, to colors: inout [TypstLexer.Kind?]) {
        for i in paint.range.location..<NSMaxRange(paint.range) { colors[i] = nil }
        for span in paint.spans {
            for i in span.range.location..<NSMaxRange(span.range) { colors[i] = span.kind }
        }
    }
}
