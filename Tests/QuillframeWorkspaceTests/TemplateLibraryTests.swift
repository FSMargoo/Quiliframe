import Darwin
import Foundation
@testable import QuillframeWorkspace
import Testing

struct TemplateLibraryTests {
    @Test func importsAnIndependentCopyAndPreservesUTF8BytesAcrossReopening() throws {
        try withFixture { fixture, directory in
            let library = TemplateLibrary(directory: directory)
            #expect(try library.list().isEmpty)
            #expect(!FileManager.default.fileExists(atPath: directory.path))
            let source = "\u{feff}你好，世界\r\n#let café = \"e\u{0301}\"\n"
            let original = try write("讲义.TYP", in: fixture, text: source)
            let template = try library.add(from: original)
            #expect(template.filename == "讲义.TYP")
            #expect(Data(template.source.utf8) == Data(source.utf8))
            #expect(try Data(contentsOf: original) == Data(source.utf8))

            try Data("changed outside the library".utf8).write(to: original)
            let reopened = TemplateLibrary(directory: directory)
            let independent = try #require(reopened.list().first)
            #expect(independent == template)
            #expect(Data(independent.source.utf8) == Data(source.utf8))
            try reopened.remove(template.id)
            #expect(try TemplateLibrary(directory: directory).list().isEmpty)
            #expect(try Data(contentsOf: original) == Data("changed outside the library".utf8))
        }
    }

    @Test func duplicateNamesStaySeparateAndSortDeterministically() throws {
        try withFixture { fixture, directory in
            let library = TemplateLibrary(directory: directory)
            let other = fixture.appendingPathComponent("other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
            let z = try library.add(from: write("z.typ", in: fixture, text: "Z"))
            let a = try library.add(from: write("A.typ", in: fixture, text: "A"))
            let first = try library.add(from: write("重复.typ", in: fixture, text: "一"))
            let second = try library.add(from: write("重复.typ", in: other, text: "二"))
            #expect(first.id != second.id)
            let duplicates = [first, second].sorted { $0.id.uuidString < $1.id.uuidString }
            #expect(try TemplateLibrary(directory: directory).list() == [a, z] + duplicates)

            try library.remove(first.id)
            try library.remove(first.id)
            #expect(try library.list() == [a, z, second])
            #expect(try Data(contentsOf: fixture.appendingPathComponent("重复.typ")) == Data("一".utf8))
            #expect(try Data(contentsOf: other.appendingPathComponent("重复.typ")) == Data("二".utf8))
        }
    }

    @Test func rejectsNonlocalInvalidAndNonregularSelections() throws {
        try withFixture { fixture, directory in
            let library = TemplateLibrary(directory: directory)
            let fm = FileManager.default
            for locator in ["https://example.com/main.typ", "file://example.com/main.typ"] {
                let url = try #require(URL(string: locator))
                #expect(throws: TemplateLibraryError.invalidSelection) { try library.add(from: url) }
            }
            let notTypst = try write("notes.txt", in: fixture, text: "not Typst")
            #expect(throws: TemplateLibraryError.unsupportedFile("notes.txt")) { try library.add(from: notTypst) }
            let malformed = fixture.appendingPathComponent("broken.typ")
            try Data([0xC0, 0xAF]).write(to: malformed)
            #expect(throws: TemplateLibraryError.invalidUTF8("broken.typ")) { try library.add(from: malformed) }
            let unsafe = try write("not\\safe.typ", in: fixture, text: "not a safe basename")
            #expect(throws: TemplateLibraryError.invalidFilename) { try library.add(from: unsafe) }

            let valid = try write("real.typ", in: fixture, text: "real")
            let link = fixture.appendingPathComponent("link.typ")
            try fm.createSymbolicLink(at: link, withDestinationURL: valid)
            #expect(throws: TemplateLibraryError.notRegularFile("link.typ")) { try library.add(from: link) }
            let folder = fixture.appendingPathComponent("folder.typ", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            #expect(throws: TemplateLibraryError.notRegularFile("folder.typ")) { try library.add(from: folder) }
            let fifo = fixture.appendingPathComponent("fifo.typ")
            try #require(mkfifo(fifo.path, 0o600) == 0)
            #expect(throws: TemplateLibraryError.notRegularFile("fifo.typ")) { try library.add(from: fifo) }
            #expect(try library.list().isEmpty)
            #expect(!fm.fileExists(atPath: directory.path))
        }
    }

    @Test func boundsSourceAndEncodedRecordSizes() throws {
        try withFixture { fixture, directory in
            let library = TemplateLibrary(directory: directory)
            let limit = TemplateLibrary.maxSourceBytes
            let escaped = String(repeating: "\0", count: limit)
            let source = try write("largest.typ", in: fixture, text: escaped)
            let template = try library.add(from: source)
            let restored = try #require(TemplateLibrary(directory: directory).list().first)
            #expect(restored == template)
            #expect(restored.source.utf8.count == limit)
            let oversized = try write("too-big.typ", in: fixture, text: escaped + "x")
            #expect(throws: TemplateLibraryError.fileTooLarge("too-big.typ", limit)) {
                try library.add(from: oversized)
            }
            #expect(try library.list() == [template])
        }
    }

    @Test func capacityFailureLeavesExistingCopiesIntactAndRemovalFreesASlot() throws {
        try withFixture { fixture, directory in
            let library = TemplateLibrary(directory: directory)
            let source = try write("reuse.typ", in: fixture, text: "hello")
            let limit = TemplateLibrary.maxTemplates
            let added = try (0..<limit).map { _ in try library.add(from: source) }
            #expect(Set(added.map(\.id)).count == limit)
            #expect(throws: TemplateLibraryError.libraryFull(limit)) { try library.add(from: source) }
            #expect(Set(try library.list().map(\.id)) == Set(added.map(\.id)))
            try library.remove(added[0].id)
            let replacement = try library.add(from: source)
            #expect(Set(try library.list().map(\.id)) == Set(added.dropFirst().map(\.id) + [replacement.id]))
            #expect(try Data(contentsOf: source) == Data("hello".utf8))
        }
    }

    @Test func damagedEntriesAreNotLoadedAndStorageFailuresNameTheOperation() throws {
        try withFixture { fixture, directory in
            let library = TemplateLibrary(directory: directory)
            let source = try write("source.typ", in: fixture, text: "original")
            let template = try library.add(from: source)
            _ = try write("something.json", in: directory, text: "unrelated")
            _ = try write("\(UUID().uuidString).json", in: directory, text: "invalid JSON")
            _ = try write("\(UUID().uuidString).json", in: directory, text: #"{"filename":"/outside.typ","source":"no"}"#)
            let fm = FileManager.default
            let symlinkID = UUID()
            let link = directory.appendingPathComponent("\(symlinkID.uuidString).json")
            let validRecord = directory.appendingPathComponent("\(template.id.uuidString).json")
            try fm.createSymbolicLink(at: link, withDestinationURL: validRecord)
            #expect(try library.list() == [template])
            try library.remove(symlinkID)
            #expect(try library.list() == [template])
            #expect(try Data(contentsOf: source) == Data("original".utf8))

            let alias = fixture.appendingPathComponent("alias", isDirectory: true)
            try fm.createSymbolicLink(at: alias, withDestinationURL: directory)
            let redirected = TemplateLibrary(directory: alias)
            do {
                _ = try redirected.add(from: source)
                Issue.record("Symlink library should not accept additions")
            } catch {
                #expect(error.localizedDescription.contains("save personal template"))
            }
            #expect(throws: TemplateLibraryError.self) { try redirected.list() }
            #expect(throws: TemplateLibraryError.self) { try redirected.remove(template.id) }
            #expect(try library.list() == [template])
        }
    }

    private func withFixture(_ operation: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let fixture = fm.temporaryDirectory.appendingPathComponent("quillframe-template-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture) }
        // Production application support subfolders also need lazy creation.
        let library = fixture.appendingPathComponent("support", isDirectory: true).appendingPathComponent("templates", isDirectory: true)
        try operation(fixture, library)
    }

    @discardableResult
    private func write(_ name: String, in parent: URL, text: String) throws -> URL {
        let url = parent.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
}
