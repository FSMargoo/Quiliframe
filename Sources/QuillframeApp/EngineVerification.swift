import Darwin
import Foundation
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
            var sample: CompileResult?
            for template in [.studio, .blank, .article, .notes] as [DocumentTemplate] {
                let result = try await engine.compile(CompileRequest(root: nil, entry: template.filename,
                    overlays: [template.filename: template.source]))
                let errors = result.diagnostics.filter { $0.severity == .error }
                guard result.pdf?.starts(with: Array("%PDF-".utf8)) == true,
                      result.pageCount == (template.id == "studio" ? 2 : 1), errors.isEmpty else {
                    throw Failure.assertion("\(template.name) did not compile as expected: \(result.diagnostics.map(\.message).joined(separator: "; ")) [pages=\(result.pageCount)]")
                }
                if template.id == "studio" { sample = result }
                print("PASS \(template.name): \(result.pageCount) page(s), \(result.pdf?.count ?? 0) bytes, \(Int(result.elapsedMs.rounded())) ms Typst")
            }
            guard sample != nil else { throw Failure.assertion("Studio sample not compiled") }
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
