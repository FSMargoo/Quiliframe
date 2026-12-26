import CoreGraphics
import CoreText
import Darwin
import Foundation
import PDFKit
import QuillframeCore

/// Runs through the exact bundled ABI without launching the desktop UI.
enum EngineVerification {
    private enum Failure: LocalizedError {
        case assertion(String)
        var errorDescription: String? { if case let .assertion(message) = self { return message }; return nil }
    }

    static func run() async {
        do {
            let args = CommandLine.arguments
            let engine: CompilerService
            if let flag = args.firstIndex(of: "--engine-library"), args.indices.contains(flag + 1) {
                engine = CompilerService(libraryURL: URL(fileURLWithPath: args[flag + 1]))
            } else {
                engine = CompilerService()
            }
            let started = ProcessInfo.processInfo.systemUptime
            let version = try await engine.prepare()
            for template in DocumentTemplate.all {
                guard case let .text(filename, source) = template.content else { continue }
                let result = try await engine.compile(CompileRequest(root: nil, entry: filename, overlays: [filename: source]))
                let errors = result.diagnostics.filter { $0.severity == .error }
                let isStudio = template.id == DocumentTemplate.studio.id
                guard let pdf = result.pdf, pdf.starts(with: Array("%PDF-".utf8)),
                      result.pageCount == (isStudio ? 2 : 1), errors.isEmpty else {
                    throw Failure.assertion("\(template.name) did not compile as expected: \(result.diagnostics.map(\.message).joined(separator: "; ")) [pages=\(result.pageCount)]")
                }
                if template.id == DocumentTemplate.defaultForNewDocument.id {
                    try verifyChinesePDF(pdf, text: ["中文文档标题", "English text in CMU Serif"])
                }
                if template.id == DocumentTemplate.notesOrganizer.id {
                    try verifyChinesePDF(pdf, text: ["笔记整理", "目录", "小结", "结果与证据", "原因与教训"])
                    try await verifyNotebook(engine, starter: pdf, source: source)
                }
                print("PASS \(template.name): \(result.pageCount) page(s), \(pdf.count) bytes, \(Int(result.elapsedMs.rounded())) ms Typst")
            }
            if let flag = args.firstIndex(of: "--cuc-fixture"), args.indices.contains(flag + 1) {
                try await verifyCUC(engine, root: URL(fileURLWithPath: args[flag + 1], isDirectory: true))
            }
            let nestedSource = "= Chapter\n这里是一段文字。 42"
            let current = try await engine.compile(CompileRequest(root: nil, entry: "main.typ", overlays: [
                "main.typ": "#include \"sections/intro.typ\"", "sections/intro.typ": nestedSource
            ]))
            guard let destination = try await engine.reveal(path: "sections/intro.typ", line: 1, column: 4, for: current.ticket),
                  destination.page == 1, destination.x >= 0, destination.y >= 0,
                  let source = try await engine.source(at: destination, for: current.ticket),
                  source.path == "sections/intro.typ", source.line == 1 else {
                throw Failure.assertion("source/PDF synchronization did not round-trip to the included file")
            }
            try await verifyCompletion(engine)
            guard let stillThere = try await engine.reveal(path: "sections/intro.typ", line: 1, column: 4, for: current.ticket),
                  stillThere.page == destination.page, stillThere.x == destination.x, stillThere.y == destination.y,
                  let stillHere = try await engine.source(at: destination, for: current.ticket),
                  stillHere.path == source.path, stillHere.line == source.line, stillHere.column == source.column else {
                throw Failure.assertion("completion replaced the active source/PDF synchronization snapshot")
            }
            let broken = try await engine.compile(CompileRequest(root: nil, entry: "error.typ",
                overlays: ["error.typ": "排版 🙂 #quillnonexistent()" ]))
            guard broken.pdf == nil, broken.diagnostics.contains(where: {
                $0.severity == .error && $0.line == 1 && ($0.column ?? 0) > 8 && $0.path == "error.typ"
            }) else { throw Failure.assertion("expected a structured UTF-8 diagnostic") }
            let stale = try await engine.reveal(path: "sections/intro.typ", line: 1, column: 4, for: current.ticket)
            guard stale == nil else { throw Failure.assertion("an outdated preview still responded to source sync") }
            let elapsed = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            print("PASS Typst \(version): custom math, nested overlays, PDF sync, official autocomplete, errors, and stale snapshot isolation (\(elapsed) ms total)")
            exit(EXIT_SUCCESS)
        } catch {
            FileHandle.standardError.write(Data("Engine verification failed: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func verifyNotebook(_ engine: CompilerService, starter: Data, source: String) async throws {
        let titles = ["阅读：把摘录写成自己的话", "试验：让旧笔记更容易查找"]
        _ = try verifyNotebookPDF(starter, titles: titles)
        guard let body = source.range(of: "\n= \(titles[0])\n") else {
            throw Failure.assertion("Cannot locate the notebook body")
        }
        let layout = String(source[..<body.lowerBound])
        // Replace the examples using only normal markup. A long index needs to
        // break across pages and point to the new numbering and destinations.
        let addedTitles = (1...50).map { "追加笔记 \($0)" }
        let entries = addedTitles.map { "\n= \($0)\n== 补充细节\n#lorem(65)\n" }.joined()
        let filename = "notes-organizer-stress.typ"
        let result = try await engine.compile(CompileRequest(root: nil, entry: filename, overlays: [filename: layout + entries]))
        guard let data = result.pdf, result.diagnostics.isEmpty else {
            throw Failure.assertion("Notebook stress fixture failed: \(result.diagnostics.map(\.message).joined(separator: "; "))")
        }
        let indexPages = try verifyNotebookPDF(data, titles: addedTitles)
        guard indexPages > 1, result.pageCount > indexPages else {
            throw Failure.assertion("The notebook index did not flow across pages")
        }
        print("PASS notebook: \(addedTitles.count) autogenerated entries, \(indexPages)-page index, and matching PDF destinations")
    }

    private static func verifyNotebookPDF(_ data: Data, titles: [String]) throws -> Int {
        guard let pdf = PDFDocument(data: data), let root = pdf.outlineRoot,
              root.numberOfChildren == titles.count,
              pdf.page(at: 0)?.string?.contains("\(titles.count) 条笔记") == true else {
            throw Failure.assertion("Notebook count or PDF bookmarks do not match its top-level headings")
        }
        var rows: [(text: String, target: PDFDestination)] = []
        var indexPages = 0
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            let links = page.annotations.filter { $0.type == "Link" }.sorted { $0.bounds.midY > $1.bounds.midY }
            let visibleRows = links.compactMap { link -> (String, PDFDestination)? in
                guard let target = link.destination ?? (link.action as? PDFActionGoTo)?.destination,
                      let text = page.selection(for: link.bounds.insetBy(dx: -1, dy: -2))?.string,
                      !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
                return (text, target)
            }
            if !visibleRows.isEmpty { indexPages += 1 }
            rows += visibleRows
        }
        guard rows.count == titles.count else {
            throw Failure.assertion("Expected one index link per note, found \(rows.count)")
        }
        for (index, title) in titles.enumerated() {
            let label = "\(index + 1) \(title)"
            let row = rows[index]
            guard let bookmark = root.child(at: index), bookmark.label == label,
                  let target = bookmark.destination ?? (bookmark.action as? PDFActionGoTo)?.destination,
                  let page = target.page, let linkedPage = row.target.page,
                  pdf.index(for: page) == pdf.index(for: linkedPage), row.target.point == target.point,
                  row.text.hasPrefix(label + " "),
                  let pageNumber = row.text.split(whereSeparator: \.isWhitespace).last.flatMap({ Int($0) }),
                  pageNumber == pdf.index(for: page) + 1 else {
                throw Failure.assertion("Index row, page number or PDF destination did not match \(label)")
            }
        }
        return indexPages
    }

    private static func verifyChinesePDF(_ data: Data, text expected: [String]) throws {
        guard let pdfText = PDFDocument(data: data)?.string, expected.allSatisfy(pdfText.contains),
              let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider) else {
            throw Failure.assertion("Chinese template text did not round-trip from the PDF")
        }
        // Inspect the fonts that made it into the PDF, not just the names in the Typst source.
        var names = Set<String>()
        for index in 1...pdf.numberOfPages {
            guard let page = pdf.page(at: index), let dictionary = page.dictionary else { continue }
            var resources: CGPDFDictionaryRef?
            var fonts: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(dictionary, "Resources", &resources), let resources,
                  CGPDFDictionaryGetDictionary(resources, "Font", &fonts), let fonts else { continue }
            withUnsafeMutablePointer(to: &names) { names in
                CGPDFDictionaryApplyFunction(fonts, { _, value, context in
                    var font: CGPDFDictionaryRef?
                    var baseFont: UnsafePointer<CChar>?
                    guard CGPDFObjectGetValue(value, .dictionary, &font), let font,
                          CGPDFDictionaryGetName(font, "BaseFont", &baseFont), let baseFont else { return }
                    let name = String(cString: baseFont).split(separator: "+", maxSplits: 1).last.map(String.init) ?? ""
                    let face = name.hasSuffix("-Identity-H") ? String(name.dropLast("-Identity-H".count)) : name
                    context?.assumingMemoryBound(to: Set<String>.self).pointee.insert(face)
                }, names)
            }
        }
        guard names.contains("CMUSerif-Roman") else {
            throw Failure.assertion("Expected CMU Serif in the PDF, saw \(names.sorted())")
        }
        if (CTFontManagerCopyAvailableFontFamilyNames() as? [String])?.contains("Songti SC") == true {
            guard names.isSuperset(of: ["STSongti-SC-Regular", "STSongti-SC-Bold"]) else {
                throw Failure.assertion("Expected regular and bold Songti SC in the PDF, saw \(names.sorted())")
            }
        }
        print("PASS Chinese/English PDF font resources: \(names.sorted().joined(separator: ", "))")
    }

    private static func verifyCUC(_ engine: CompilerService, root: URL) async throws {
        let result = try await engine.compile(CompileRequest(root: root.path, entry: "main.typ", overlays: [:]))
        guard let data = result.pdf, let pdf = PDFDocument(data: data), pdf.pageCount == 6,
              let cover = pdf.page(at: 0), cover.bounds(for: .mediaBox).size == CGSize(width: 960, height: 540),
              (cover.string ?? "").contains("在此输入标题"),
              (pdf.page(at: 1)?.string ?? "").contains("Table of Contents"),
              !result.diagnostics.contains(where: { $0.severity == .error }) else {
            throw Failure.assertion("CUC Slides did not render the six original 16:9 slides: \(result.diagnostics.map(\.message))")
        }
        print("PASS exact CUC Slides project: 6 × 16:9 slides with the original theme and images")
    }

    private static func verifyCompletion(_ engine: CompilerService) async throws {
        let code = "#al"
        let function = try await engine.complete(CompletionRequest(root: nil, entry: "complete.typ",
            overlays: ["complete.typ": code], path: "complete.typ", cursorByte: code.utf8.count))
        guard function.replaceStartByte == 1, function.replaceEndByte == 3,
              let align = function.items.first(where: { $0.label == "align" }), align.kind == "func",
              align.apply == "align(${})", align.insertion.text == "align()",
              align.insertion.selection == NSRange(location: 6, length: 0) else {
            throw Failure.assertion("official function completion did not return align with its call snippet")
        }

        let partialInvocation = "#align()"
        let invocation = try await engine.complete(CompletionRequest(root: nil, entry: "complete.typ",
            overlays: ["complete.typ": partialInvocation], path: "complete.typ", cursorByte: 3))
        guard invocation.replacementRange(in: partialInvocation) == NSRange(location: 1, length: 5),
              let existingAlign = invocation.items.first(where: { $0.label == "align" }),
              existingAlign.insertion.text == "align" else {
            throw Failure.assertion("mid-identifier completion did not preserve the existing parentheses")
        }

        // The UTF-16 caret is before the existing close paren, after CJK and an emoji.
        let parameterHead = "中🙂 #set text("
        let parameterPrefix = parameterHead + "siz"
        let parameterSource = parameterPrefix + ")"
        guard let caret = CompletionRequest.cursorByte(atUTF16Offset: parameterPrefix.utf16.count, in: parameterSource),
              caret == parameterPrefix.utf8.count, caret > parameterPrefix.utf16.count else {
            throw Failure.assertion("completion caret did not convert from UTF-16 to UTF-8")
        }
        let parameters = try await engine.complete(CompletionRequest(root: nil, entry: "complete.typ",
            overlays: ["complete.typ": parameterSource], path: "complete.typ", cursorByte: caret))
        guard parameters.replaceStartByte == parameterHead.utf8.count, parameters.replaceEndByte == caret,
              parameters.replacementRange(in: parameterSource) == NSRange(location: parameterHead.utf16.count, length: 3),
              let size = parameters.items.first(where: { $0.label == "size" }), size.kind == "param",
              size.insertion.text == "size: ", size.insertion.selection == NSRange(location: 6, length: 0) else {
            throw Failure.assertion("official named-argument completion did not return size at the Unicode-adjusted caret")
        }

        let unfinished = try await engine.complete(CompletionRequest(root: nil, entry: "complete.typ",
            overlays: ["complete.typ": parameterPrefix], path: "complete.typ", cursorByte: caret))
        guard unfinished.replaceStartByte == parameterHead.utf8.count, unfinished.replaceEndByte == caret,
              unfinished.items.contains(size) else {
            throw Failure.assertion("official argument completion did not work before the closing parenthesis was typed")
        }

        let localHead = "#let quill-local = 7\n中文🙂 #"
        let localSource = localHead + "quill-lo"
        let binding = try await engine.complete(CompletionRequest(root: nil, entry: "complete.typ",
            overlays: ["complete.typ": localSource], path: "complete.typ", cursorByte: localSource.utf8.count))
        guard binding.replaceStartByte == localHead.utf8.count, binding.replaceEndByte == localSource.utf8.count,
              binding.items.contains(where: { $0.label == "quill-local" && $0.kind == "constant" && $0.apply == nil }) else {
            throw Failure.assertion("official completion did not resolve a custom local binding")
        }

        let chapter = "chapters/chapter.typ"
        let chapterHead = "#import \"../content.typ\": *\n中文🙂 #"
        let chapterSource = chapterHead + "nested-va"
        let nested = try await engine.complete(CompletionRequest(root: nil, entry: "main.typ",
            overlays: ["main.typ": "#include \"\(chapter)\"", chapter: chapterSource,
                       "content.typ": "#let nested-value = 7"], path: chapter, cursorByte: chapterSource.utf8.count))
        guard nested.replaceStartByte == chapterHead.utf8.count, nested.replaceEndByte == chapterSource.utf8.count,
              nested.items.contains(where: { $0.label == "nested-value" && $0.kind == "constant" && $0.detail == "7" }) else {
            throw Failure.assertion("official completion did not resolve an imported binding from a nested unsaved overlay")
        }
        try await verifyMathCompletion(engine)
        print("PASS official autocomplete: functions, named arguments, local/imported bindings, math, and UTF-8 replacement ranges")
    }

    private static func verifyMathCompletion(_ engine: CompilerService) async throws {
        let name = "math.typ"
        let cases: [(head: String, prefix: String, suffix: String, label: String, insertion: String)] = [
            ("前🙂 $", "fra", " $", "frac", "frac()"),
            ("$", "fra", "", "frac", "frac()"),
            ("$\n  ", "sq", "\n$", "sqrt", "sqrt()"),
            ("$arrow.", "r", "$", "r", "r"),
        ]
        for example in cases {
            let before = example.head + example.prefix
            let source = before + example.suffix
            let response = try await engine.complete(CompletionRequest(root: nil, entry: name,
                overlays: [name: source], path: name, cursorByte: before.utf8.count))
            guard response.replacementRange(in: source) == NSRange(location: example.head.utf16.count,
                                                                  length: example.prefix.utf16.count),
                  response.items.contains(where: { $0.label == example.label && $0.insertion.text == example.insertion }) else {
                throw Failure.assertion("official math completion for \(example.label) did not insert at the math caret")
            }
        }
    }
}
