import Dispatch
import Foundation
import Testing
@testable import QuillframeCore

struct CompilerSupportTests {
    @Test func coalescesRequestsWhileWorkRuns() throws {
        var scheduler = CompileScheduler()
        let idle = scheduler.begin()
        #expect(idle == nil)
        scheduler.request()
        let firstAttempt = scheduler.begin()
        let first = try #require(firstAttempt)
        scheduler.request()
        #expect(!scheduler.requested, "don’t queue a duplicate compile of the same input")
        scheduler.invalidate()
        scheduler.request()
        scheduler.invalidate()
        scheduler.request()
        let busy = scheduler.begin()
        #expect(busy == nil)
        let finishedOld = scheduler.finish(first)
        #expect(!finishedOld)
        let latestAttempt = scheduler.begin()
        let latest = try #require(latestAttempt)
        #expect(latest.revision == 2)
        #expect(latest.id != first.id)
        let finishedLatest = scheduler.finish(latest)
        #expect(finishedLatest)
        let done = scheduler.begin()
        #expect(done == nil)
    }

    @Test func manualModeDoesNotCompileWhenObsoleteWorkFinishes() throws {
        var scheduler = CompileScheduler()
        scheduler.request()
        let beforeAttempt = scheduler.begin()
        let before = try #require(beforeAttempt)
        scheduler.invalidate()
        let finishedOld = scheduler.finish(before)
        #expect(!finishedOld)
        let idle = scheduler.begin()
        #expect(idle == nil)
        scheduler.request()
        let afterAttempt = scheduler.begin()
        let after = try #require(afterAttempt)
        let finishedWrong = scheduler.finish(before)
        #expect(!finishedWrong)
        #expect(scheduler.running == after)
        let finishedNew = scheduler.finish(after)
        #expect(finishedNew)
    }

    @Test func cjkAndEmojiPositions() {
        let text = "a\r\n中🙂e\u{301}\r#id"
        #expect(SourceCoordinates.utf8Column(fromScalar: 3, line: 2, in: text) == 8)
        #expect(SourceCoordinates.utf8Column(fromScalar: 4, line: 2, in: text) == 9)
        #expect(SourceCoordinates.scalarColumn(fromUTF8: 8, line: 2, in: text) == 3)
        #expect(SourceCoordinates.scalarColumn(fromUTF8: 7, line: 2, in: text) == 2)
        #expect(SourceCoordinates.scalarColumn(fromUTF8: 11, line: 2, in: text) == 5)
        #expect(SourceCoordinates.scalarColumn(fromUTF8: 3, line: 3, in: text) == 3)
    }

    @Test func columnsClampToLineBounds() {
        let text = "\nfoo bar\n"
        #expect(SourceCoordinates.utf8Column(fromScalar: 9_000, line: 2, in: text) == 8)
        #expect(SourceCoordinates.utf8Column(fromScalar: 3, line: 3, in: text) == 1)
        #expect(SourceCoordinates.scalarColumn(fromUTF8: 10, line: 0, in: text) == 1)
        #expect(SourceCoordinates.scalarColumn(fromUTF8: -1, line: 2, in: text) == 1)
    }

    @Test func blankLinePreviewAnchorsKeepPrecedingUnicodeTextInView() {
        let text = "\n中文🙂\r\n \t\u{2028}"
        let start = SourceCoordinates.previewAnchor(line: 1, column: 1, in: text)
        let unicode = SourceCoordinates.previewAnchor(line: 2, column: 3, in: text)
        let separator = SourceCoordinates.previewAnchor(line: 3, column: 2, in: text)
        let end = SourceCoordinates.previewAnchor(line: 4, column: 1, in: text)
        #expect(start.line == 1 && start.column == 1)
        #expect(unicode.line == 2 && unicode.column == 7)
        #expect(separator.line == 2 && separator.column == 11)
        #expect(end.line == 2 && end.column == 11)
    }

    @Test func draftRequestExplicitlyEncodesNullRoot() throws {
        let request = CompileRequest(root: nil, entry: "test.typ", overlays: ["test.typ": "= Hello"])
        let json = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: json) as? [String: Any])
        #expect(object["root"] is NSNull)
        #expect(object["allowNetwork"] as? Bool == false)
    }

    @Test func completionRequestUsesUnsavedTargetAndHardDisablesNetwork() throws {
        let request = CompletionRequest(root: nil, entry: "main.typ", overlays: ["chapters/one.typ": "🙂 #te"],
                                        path: "chapters/one.typ", cursorByte: 8, explicit: true)
        let data = try JSONEncoder().encode(request)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(object["root"] is NSNull)
        #expect(object["entry"] as? String == "main.typ")
        #expect(object["allowNetwork"] as? Bool == false)
        #expect(object["path"] as? String == "chapters/one.typ")
        #expect(object["cursorByte"] as? Int == 8)
        #expect(object["explicit"] as? Bool == true)
        #expect(object["overlays"] as? [String: String] == ["chapters/one.typ": "🙂 #te"])
    }

    @Test func completionOffsetsRequireScalarBoundaries() {
        let text = "中🙂e\u{301} #align"
        #expect(CompletionRequest.cursorByte(atUTF16Offset: 3, in: text) == 7)
        #expect(CompletionRequest.cursorByte(atUTF16Offset: 4, in: text) == 8)
        #expect(CompletionRequest.cursorByte(atUTF16Offset: 2, in: text) == nil)
        #expect(CompletionRequest.cursorByte(atUTF16Offset: Int.max, in: text) == nil)
        #expect(CompletionRequest.cursorByte(atUTF16Offset: -1, in: text) == nil)
        let aroundEmoji = CompletionResponse(replaceStartByte: 3, replaceEndByte: 7, items: [])
        #expect(aroundEmoji.replacementRange(in: text) == NSRange(location: 1, length: 2))
        let aroundToken = CompletionResponse(replaceStartByte: 12, replaceEndByte: 17, items: [])
        #expect(aroundToken.replacementRange(in: text) == NSRange(location: 7, length: 5))
        for (start, end) in [(4, 7), (3, 6), (-1, 7), (7, 6), (7, Int.max)] {
            let invalid = CompletionResponse(replaceStartByte: start, replaceEndByte: end, items: [])
            #expect(invalid.replacementRange(in: text) == nil)
        }
    }

    @Test func officialSnippetsFlattenToPlainTextAndPlaceCaret() throws {
        let json = #"{"replaceStartByte":4,"replaceEndByte":7,"items":[{"label":"align","apply":"align(${})","kind":"func","detail":null},{"label":"quill-local","apply":null,"kind":"constant","detail":"7"}]}"#
        let decoded = try JSONDecoder().decode(CompletionResponse.self, from: Data(json.utf8))
        let function = try #require(decoded.items.first)
        #expect(function.insertion.text == "align()")
        #expect(function.insertion.selection == NSRange(location: 6, length: 0))
        let constant = try #require(decoded.items.last)
        #expect(constant.insertion.text == "quill-local")
        #expect(constant.insertion.selection == NSRange(location: 11, length: 0))

        let multiple = CompletionItem(label: "formula", apply: "🙂${中🙂}_${2:2}", kind: "syntax")
        #expect(multiple.insertion.text == "🙂中🙂_2")
        #expect(multiple.insertion.selection == NSRange(location: 2, length: 3))
        let math = CompletionItem(label: "inline math", apply: "$${x}$", kind: "syntax")
        #expect(math.insertion.text == "$x$")
        #expect(math.insertion.selection == NSRange(location: 1, length: 1))
        let literal = CompletionItem(label: "draft", apply: #""${draft}.typ""#, kind: "path")
        #expect(literal.insertion.text == #""${draft}.typ""#)
        let key = CompletionItem(label: "${draft}", apply: #"at("${draft}")"#, kind: "constant")
        #expect(key.insertion.text == #"at("${draft}")"#)
    }

    @Test func latestCompletionSkipsObsoletePendingWork() async throws {
        let queue = LatestCompletionQueue()
        let release = DispatchSemaphore(value: 0)
        let started = AsyncStream.makeStream(of: Void.self)
        let response = CompletionResponse(replaceStartByte: 1, replaceEndByte: 1, items: [])
        var signal = started.stream.makeAsyncIterator()
        let first = Task {
            try await queue.submit {
                started.continuation.yield(())
                started.continuation.finish()
                _ = release.wait(timeout: .now() + 5)
                return response
            }
        }
        _ = await signal.next()
        let second = Task {
            try await queue.submit {
                Issue.record("Superseded pending work reached the native queue")
                return response
            }
        }
        await #expect(throws: CancellationError.self) { try await first.value }
        let third = Task { try await queue.submit { response } }
        await #expect(throws: CancellationError.self) { try await second.value }
        release.signal()
        let received = try await third.value
        #expect(received == response)
    }

    @Test func cancellingPendingCompletionSkipsItsWork() async {
        let queue = LatestCompletionQueue()
        let release = DispatchSemaphore(value: 0)
        let started = AsyncStream.makeStream(of: Void.self)
        let response = CompletionResponse(replaceStartByte: 0, replaceEndByte: 0, items: [])
        var signal = started.stream.makeAsyncIterator()
        let blocking = Task {
            try await queue.submit {
                started.continuation.yield(())
                started.continuation.finish()
                _ = release.wait(timeout: .now() + 5)
                return response
            }
        }
        _ = await signal.next()
        let pending = Task {
            try await queue.submit {
                Issue.record("Cancelled pending work reached the native queue")
                return response
            }
        }
        await #expect(throws: CancellationError.self) { try await blocking.value }
        pending.cancel()
        await #expect(throws: CancellationError.self) { try await pending.value }
        release.signal()
    }

    @Test func explicitMissingLibraryReturnsAnActionableError() async {
        let compiler = CompilerService(libraryURL: nil)
        await #expect(throws: CompilerServiceError.missingLibrary) {
            _ = try await compiler.prepare()
        }
        await #expect(throws: CompilerServiceError.missingLibrary) {
            _ = try await compiler.complete(CompletionRequest(root: nil, entry: "test.typ",
                                                              overlays: [:], path: "test.typ", cursorByte: 0))
        }
    }
}
