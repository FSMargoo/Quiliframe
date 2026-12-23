import Foundation
import QuillframeWorkspace
import Testing

struct ProjectExportTests {
    @Test func exportsExplicitFilesWithOverlaysAndBinaryAssets() throws {
        try withFixture { temporary, source in
            let main = try ProjectPath("main.typ")
            let chapter = try ProjectPath("章节/\u{0301}笔记.typ")
            let asset = try ProjectPath("assets/图.png")
            let hidden = try ProjectPath(".git/config")
            let unlisted = try ProjectPath("unlisted.typ")
            let bytes = Data([0, 0xff, 0xed, 0xa0, 0x80, 0xfe, 42])
            try put(Data("old".utf8), at: main, in: source)
            try put(Data("保留".utf8), at: chapter, in: source)
            try put(bytes, at: asset, in: source)
            try put(Data("private".utf8), at: hidden, in: source)
            try put(Data("private".utf8), at: unlisted, in: source)
            let folder = temporary.appendingPathComponent("导出的工程", isDirectory: true)
            let draft = "\u{feff}未保存の修订\r\n😀\n"
            try ProjectExport.exportFolder(in: source, paths: [chapter, main, asset, main],
                                           overlays: [main: draft, unlisted: "secret"], to: folder)

            let canonical = try ProjectStore.canonicalRoot(folder)
            #expect(Set(try ProjectStore.listFiles(in: canonical)) == Set([main, chapter, asset]))
            #expect(try Data(contentsOf: main.url(in: folder)) == Data(draft.utf8))
            #expect(try Data(contentsOf: asset.url(in: folder)) == bytes)
            #expect(try Data(contentsOf: chapter.url(in: folder)) == Data("保留".utf8))
            #expect(try Data(contentsOf: main.url(in: source)) == Data("old".utf8))
            #expect(!FileManager.default.fileExists(atPath: hidden.url(in: folder).path))
            #expect(Set(try contents(temporary)) == Set(["source", "导出的工程"]))
        }
    }

    @Test func zipRoundTripsExactNamesAndBytesWithoutEnclosingDirectory() throws {
        try withFixture { temporary, source in
            let main = try ProjectPath("main.typ")
            let asset = try ProjectPath("插图/-original (1).bin")
            let ignored = try ProjectPath("elsewhere.txt")
            let bytes = Data([0, 1, 2, 0xff, 0, 0x80])
            try put(bytes, at: asset, in: source)
            try put(Data("not part of the project".utf8), at: ignored, in: source)
            let archive = temporary.appendingPathComponent("-打包 (1).zip")
            try ProjectExport.exportZIP(in: source, paths: [main, asset], overlays: [main: "こんにちは"], to: archive)
            #expect(Set(try contents(temporary)) == Set(["source", "-打包 (1).zip"]))
            let unpacked = temporary.appendingPathComponent("unpacked", isDirectory: true)
            try extract(archive, to: unpacked)
            #expect(Set(try contents(unpacked)) == Set(["main.typ", "插图"]))
            #expect(try Data(contentsOf: main.url(in: unpacked)) == Data("こんにちは".utf8))
            #expect(try Data(contentsOf: asset.url(in: unpacked)) == bytes)
        }
    }

    @Test func exportsSingleFileDraftWithoutProjectRoot() throws {
        try withFixture { temporary, _ in
            let main = try ProjectPath("草稿.typ")
            let folder = temporary.appendingPathComponent("draft", isDirectory: true)
            let archive = temporary.appendingPathComponent("draft.zip")
            let text = "#set text(lang: \"zh\")\n无磁盘草稿\n"
            try ProjectExport.exportFolder(in: nil, paths: [main], overlays: [main: text], to: folder)
            try ProjectExport.exportZIP(in: nil, paths: [main], overlays: [main: text], to: archive)
            let unpacked = temporary.appendingPathComponent("draft-unpacked", isDirectory: true)
            try extract(archive, to: unpacked)
            #expect(try contents(folder) == ["草稿.typ"])
            #expect(try Data(contentsOf: main.url(in: folder)) == Data(text.utf8))
            #expect(try Data(contentsOf: main.url(in: unpacked)) == Data(text.utf8))
        }
    }

    @Test func rejectsExistingDestinationsWithoutChangingFilesOrFolders() throws {
        try withFixture { temporary, source in
            let main = try ProjectPath("main.typ")
            let fm = FileManager.default
            let existingFolder = temporary.appendingPathComponent("existing-folder", isDirectory: true)
            let existingArchive = temporary.appendingPathComponent("existing.zip")
            let dangling = temporary.appendingPathComponent("dangling.zip")
            let marker = try ProjectPath("marker")
            let missing = temporary.appendingPathComponent("missing.zip")
            let data = Data("untouched".utf8)
            try put(data, at: marker, in: existingFolder)
            try data.write(to: existingArchive)
            try fm.createSymbolicLink(at: dangling, withDestinationURL: missing)
            #expect(throws: ProjectExportError.destinationExists(existingFolder)) {
                try ProjectExport.exportFolder(in: source, paths: [main], overlays: [main: "new"], to: existingFolder)
            }
            for destination in [existingArchive, dangling] {
                #expect(throws: ProjectExportError.destinationExists(destination)) {
                    try ProjectExport.exportZIP(in: source, paths: [main], overlays: [main: "new"], to: destination)
                }
            }
            #expect(try contents(existingFolder) == ["marker"])
            #expect(try Data(contentsOf: marker.url(in: existingFolder)) == data)
            #expect(try Data(contentsOf: existingArchive) == data)
            #expect(try fm.destinationOfSymbolicLink(atPath: dangling.path) == missing.path)
            #expect(Set(try contents(temporary)) == Set(["source", "existing-folder", "existing.zip", "dangling.zip"]))
        }
    }

    @Test func rejectsProjectInternalDestinationsIncludingThroughAlias() throws {
        try withFixture { temporary, source in
            let main = try ProjectPath("main.typ")
            let subfolder = source.appendingPathComponent("inside", isDirectory: true)
            let alias = temporary.appendingPathComponent("alias", isDirectory: true)
            try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: false)
            try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: subfolder)
            let folder = source.appendingPathComponent("new folder", isDirectory: true)
            let archive = alias.appendingPathComponent("project.zip")
            #expect(throws: ProjectExportError.destinationInProject(folder)) {
                try ProjectExport.exportFolder(in: source, paths: [main], overlays: [main: "content"], to: folder)
            }
            #expect(throws: ProjectExportError.destinationInProject(archive)) {
                try ProjectExport.exportZIP(in: source, paths: [main], overlays: [main: "content"], to: archive)
            }
            #expect(try contents(source) == ["inside"])
            #expect(try contents(subfolder).isEmpty)
            #expect(Set(try contents(temporary)) == Set(["source", "alias"]))
        }
    }

    @Test func doesNotFollowLinksAtSourceLeafOrParentOrRoot() throws {
        try withFixture { temporary, source in
            let fm = FileManager.default
            let main = try ProjectPath("a-main.typ")
            let outsideDirectory = temporary.appendingPathComponent("external", isDirectory: true)
            let externalFile = try ProjectPath("outside.typ")
            let fileLink = try ProjectPath("link.typ")
            let nestedLink = try ProjectPath("linked-folder/outside.typ")
            let rootLink = temporary.appendingPathComponent("linked-root", isDirectory: true)
            let folder = temporary.appendingPathComponent("reject", isDirectory: true)
            try put(Data("untouched".utf8), at: externalFile, in: outsideDirectory)
            try fm.createSymbolicLink(at: fileLink.url(in: source), withDestinationURL: externalFile.url(in: outsideDirectory))
            try fm.createSymbolicLink(at: source.appendingPathComponent("linked-folder"), withDestinationURL: outsideDirectory)
            try fm.createSymbolicLink(at: rootLink, withDestinationURL: outsideDirectory)
            #expect(throws: ProjectStoreError.symlink(fileLink.relativePath)) {
                try ProjectExport.exportFolder(in: source, paths: [fileLink, main], overlays: [main: "pre-stage"], to: folder)
            }
            #expect(throws: ProjectStoreError.symlink("linked-folder")) {
                try ProjectExport.exportFolder(in: source, paths: [nestedLink, main], overlays: [main: "pre-stage"], to: folder)
            }
            let canonicalTemporary = try ProjectStore.canonicalRoot(temporary)
            #expect(throws: ProjectStoreError.self) {
                try ProjectExport.exportFolder(in: canonicalTemporary.appendingPathComponent("linked-root"),
                                               paths: [externalFile], to: folder)
            }
            #expect(Set(try contents(temporary)) == Set(["source", "external", "linked-root"]))
            #expect(try Data(contentsOf: externalFile.url(in: outsideDirectory)) == Data("untouched".utf8))
        }
    }

    @Test func validationAndPartialFailureLeaveNoExportOrStagingDirectory() throws {
        try withFixture { temporary, source in
            let main = try ProjectPath("a-main.typ")
            let missing = try ProjectPath("nested/missing.typ")
            let conflict = try ProjectPath("a-main.typ/nested.typ")
            let archive = temporary.appendingPathComponent("project.zip")
            for path in [".git/config", "assets/.hidden/data", "assets/Build/data", "assets/non:portable"] {
                let forbidden = try ProjectPath(path)
                #expect(throws: ProjectExportError.unsafePath(forbidden)) {
                    try ProjectExport.exportZIP(in: source, paths: [forbidden], overlays: [forbidden: "private"], to: archive)
                }
            }
            #expect(throws: ProjectExportError.noFiles) {
                try ProjectExport.exportZIP(in: source, paths: [], to: archive)
            }
            #expect(throws: ProjectExportError.missingDraft(missing)) {
                try ProjectExport.exportZIP(in: nil, paths: [main, missing], overlays: [main: "partial"], to: archive)
            }
            #expect(throws: ProjectExportError.pathCollision(conflict)) {
                try ProjectExport.exportZIP(in: nil, paths: [main, conflict], overlays: [main: "first", conflict: "second"], to: archive)
            }
            #expect(throws: ProjectStoreError.self) {
                try ProjectExport.exportZIP(in: source, paths: [main, missing], overlays: [main: "partial"], to: archive)
            }
            #expect(try contents(temporary) == ["source"])
        }
    }

    @Test func rejectsOversizedSparseAssetWithoutStagingResidue() throws {
        try withFixture { temporary, source in
            let asset = try ProjectPath("huge.bin")
            let url = asset.url(in: source)
            try Data().write(to: url)
            let file = try FileHandle(forWritingTo: url)
            try file.truncate(atOffset: 1_024 * 1_024 * 1_024 + 1)
            try file.close()
            let folder = temporary.appendingPathComponent("not-written", isDirectory: true)
            #expect(throws: ProjectExportError.limitExceeded) {
                try ProjectExport.exportFolder(in: source, paths: [asset], to: folder)
            }
            #expect(try contents(temporary) == ["source"])
        }
    }

    private func withFixture(_ operation: (URL, URL) throws -> Void) throws {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("quillframe-export-tests-\(UUID().uuidString)", isDirectory: true)
        let root = folder.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try operation(folder, ProjectStore.canonicalRoot(root))
    }

    private func contents(_ folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path)
    }

    private func put(_ bytes: Data, at path: ProjectPath, in folder: URL) throws {
        let url = path.url(in: folder)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
    }

    private func extract(_ zip: URL, to folder: URL) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        tool.arguments = ["-q", zip.path, "-d", folder.path]
        try tool.run()
        tool.waitUntilExit()
        try #require(tool.terminationStatus == 0)
    }
}
