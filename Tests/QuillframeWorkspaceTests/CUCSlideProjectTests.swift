import CryptoKit
import Foundation
import Testing
@testable import QuillframeWorkspace

struct CUCSlideProjectTests {
    typealias Deck = CUCSlideProject

    private let contents: [Deck.Member: Data] = [
        .entry: Data("#import \"cuc-slides.typ\": *\r\n标题\r\n".utf8),
        .template: Data("// Fixture, not upstream source\n".utf8),
        .cover: Data([0, 0xff, 0x02, 0x10]),
        .logo: Data([0x00, 0x03, 0xac, 0x01]),
    ]

    private var manifest: [Deck.Part] {
        Deck.Member.allCases.map { member in
            let data = contents[member]!
            return Deck.Part(
                member: member, count: data.count,
                sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            )
        }
    }

    @Test func snapshotPinsExactlyTheRequiredPaths() {
        let root = "https://raw.githubusercontent.com/FSMargoo/cuc-slider-template-typst/0de38078320309bc8e848409cc91d315877c0566/"
        #expect(Deck.upstream.absoluteString == "https://github.com/FSMargoo/cuc-slider-template-typst")
        #expect(Deck.snapshot.map { $0.member.url.absoluteString } == [
            root + "main.typ", root + "cuc-slides.typ", root + "assets/cuc-facade-cover.png",
            root + "assets/cuc-logo-white-solid.png",
        ])
        #expect(Deck.snapshot.map(\.count) == [842, 7_725, 1_010_072, 84_664])
    }

    @Test func fetchesAllFilesBeforeCreatingAnEditableProject() async throws {
        let parent = try fixture()
        defer { try? FileManager.default.removeItem(at: parent) }
        var fetched: [Deck.Member] = []
        let project = try await Deck.install(in: parent, manifest: manifest) { part in
            let currentNames = try names(in: parent)
            #expect(currentNames.isEmpty)
            fetched.append(part.member)
            return contents[part.member]!
        }
        #expect(fetched == Deck.Member.allCases)
        #expect(try names(in: parent) == ["CUC Slides"])
        #expect(try names(in: project) == ["README.md", "assets", "cuc-slides.typ", "main.typ"])
        #expect(try names(in: project.appendingPathComponent("assets")) == ["cuc-facade-cover.png", "cuc-logo-white-solid.png"])
        for (member, data) in contents {
            let path = try ProjectPath(member.rawValue)
            #expect(try Data(contentsOf: ProjectStore.resolve(path, in: project)) == data)
        }
        let attribution = try String(contentsOf: project.appendingPathComponent("README.md"), encoding: .utf8)
        #expect(attribution.contains("\(Deck.upstream.absoluteString)/tree/\(Deck.revision)"))
        #expect(try ProjectStore.open(project).entry == ProjectPath("main.typ"))
    }

    @Test func interruptedOrInvalidDownloadsLeaveNoProject() async throws {
        let parent = try fixture()
        defer { try? FileManager.default.removeItem(at: parent) }
        await #expect(throws: URLError(.networkConnectionLost)) {
            try await Deck.install(in: parent, manifest: manifest) { part in
                if part.member == .logo { throw URLError(.networkConnectionLost) }
                return contents[part.member]!
            }
        }
        #expect(try names(in: parent).isEmpty)
        for data in [Data(), Data(repeating: 0, count: contents[.logo]!.count + 1)] {
            await #expect(throws: Deck.Failure.unexpectedSize(.logo)) {
                try await Deck.install(in: parent, manifest: manifest) { part in
                    part.member == .logo ? data : contents[part.member]!
                }
            }
            #expect(try names(in: parent).isEmpty)
        }
        await #expect(throws: Deck.Failure.unexpectedContents(.logo)) {
            try await Deck.install(in: parent, manifest: manifest) { part in
                part.member == .logo ? Data(repeating: 0, count: part.count) : contents[part.member]!
            }
        }
        #expect(try names(in: parent).isEmpty)
    }

    @Test func competingInstallsPreserveExistingDirectoryFileAndSymlink() async throws {
        let parent = try fixture()
        defer { try? FileManager.default.removeItem(at: parent) }
        let folder = parent.appendingPathComponent("CUC Slides", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let sentinel = folder.appendingPathComponent("main.typ")
        let existingFile = parent.appendingPathComponent("CUC Slides 2")
        let existingLink = parent.appendingPathComponent("CUC Slides 3")
        let data = Data("existing content".utf8)
        try data.write(to: sentinel)
        try data.write(to: existingFile)
        try FileManager.default.createSymbolicLink(atPath: existingLink.path, withDestinationPath: "missing")

        async let first = Deck.stage(contents, in: parent)
        async let second = Deck.stage(contents, in: parent)
        let newNames = try await [first.lastPathComponent, second.lastPathComponent].sorted()
        #expect(newNames == ["CUC Slides 4", "CUC Slides 5"])
        #expect(try names(in: parent) == ["CUC Slides", "CUC Slides 2", "CUC Slides 3", "CUC Slides 4", "CUC Slides 5"])
        #expect(try Data(contentsOf: sentinel) == data)
        #expect(try Data(contentsOf: existingFile) == data)
        #expect(try FileManager.default.destinationOfSymbolicLink(atPath: existingLink.path) == "missing")
    }

    @Test func localStagingRejectsAnIncompleteSnapshot() throws {
        let parent = try fixture()
        defer { try? FileManager.default.removeItem(at: parent) }
        #expect(throws: Deck.Failure.incompleteSnapshot) {
            try Deck.stage([.entry: contents[.entry]!], in: parent)
        }
        #expect(try names(in: parent).isEmpty)
    }

    @Test func movedSelectedFolderDoesNotReceiveAnInstall() async throws {
        let parent = try fixture()
        defer { try? FileManager.default.removeItem(at: parent) }
        let selected = parent.appendingPathComponent("selected", isDirectory: true)
        let moved = parent.appendingPathComponent("previous", isDirectory: true)
        try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
        let original = try ProjectStore.canonicalRoot(selected)
        await #expect(throws: ProjectStoreError.changedSelection(original)) {
            try await Deck.install(in: selected, manifest: manifest) { part in
                if part.member == .logo {
                    try FileManager.default.moveItem(at: selected, to: moved)
                    try FileManager.default.createDirectory(at: selected, withIntermediateDirectories: false)
                }
                return contents[part.member]!
            }
        }
        #expect(try names(in: selected).isEmpty)
        #expect(try names(in: moved).isEmpty)
    }

    private func fixture() throws -> URL {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("quillframe-cuc-tests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        return temporary
    }

    private func names(in directory: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
    }
}
