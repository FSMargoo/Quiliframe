import Foundation
import QuillframeWorkspace
import Testing

struct ProjectStoreTests {
    @Test func testRelativePathsRejectTraversalAndAmbiguousSeparators() throws {
        for invalid in ["", "/main.typ", "//main.typ", "../main.typ", "../\u{0301}/main.typ", "dir/./main.typ",
                        "dir/../main.typ", "dir//main.typ", "dir/main.typ/", "dir\\main.typ", "main\0.typ"] {
            #expect(throws: ProjectStoreError.invalidPath(invalid)) { try ProjectPath(invalid) }
        }
        let nested = try ProjectPath("章节/\u{0301}讲义.TYP")
        #expect(nested.isTypst)
        #expect(nested.name == "\u{0301}讲义.TYP")
        #expect(nested.description == "章节/\u{0301}讲义.TYP")
        #expect(try !ProjectPath("章节/图像.png").isTypst)
        #expect(try ProjectPath("é.typ") != (try ProjectPath("e\u{0301}.typ")))
    }

    @Test func testFolderAndDirectEntrySelection() throws {
        try withFixture { fixture, root in
            let first = try add("A.TYP", to: fixture, text: "A")
            let other = try add("z.typ", to: fixture, text: "Z")
            let nested = try add("章节/\u{0301}书.typ", to: fixture, text: "文章")
            let fallback = try ProjectStore.open(fixture)
            #expect(fallback.root.path == root.path)
            #expect(fallback.entry == (try ProjectPath("A.TYP")))
            #expect(try ProjectStore.open(first) == fallback)
            #expect(try ProjectStore.open(other).entry == (try ProjectPath("z.typ")))

            _ = try add("main.typ", to: fixture, text: "Main")
            #expect(try ProjectStore.open(fixture).entry == (try ProjectPath("main.typ")))
            let direct = try ProjectStore.open(nested)
            #expect(direct.root.path == root.appendingPathComponent("章节").path)
            #expect(direct.entry == (try ProjectPath("\u{0301}书.typ")))
            #expect(try ProjectStore.read(direct.entry, in: direct.root).text == "文章")
        }
    }

    @Test func testInvalidSelectionsAndEmptyProjectHaveHumanErrors() throws {
        try withFixture { fixture, root in
            _ = try add("nested/notes.typ", to: fixture, text: "nested only")
            let missingEntry = ProjectStoreError.missingEntry(root)
            #expect(throws: missingEntry) { try ProjectStore.open(fixture) }
            #expect(missingEntry.localizedDescription.contains("main.typ"))
            let asset = try add("photo.png", to: fixture, text: "not a .typ")
            #expect(throws: ProjectStoreError.unsupportedEntry("photo.png")) { try ProjectStore.open(asset) }
            let missing = root.appendingPathComponent("missing.typ")
            #expect(throws: ProjectStoreError.notFound(missing.path)) { try ProjectStore.open(missing) }
            for invalid in ["https://example.com/main.typ", "file://example.com/main.typ"] {
                let url = try #require(URL(string: invalid))
                #expect(throws: ProjectStoreError.invalidSelection) { try ProjectStore.open(url) }
            }
        }
    }

    @Test func testListFilesReturnsStablePrefixWithHiddenBuildAndDepthExclusions() throws {
        try withFixture { fixture, root in
            for path in ["main.typ", "章节/正文.typ", "A.typ", "a/nested.typ", "a.png", "Assets/logo.svg",
                         "build/output.typ", "a/Build/result.pdf", ".git/config", ".private/file.typ", ".\u{0301}hidden.typ",
                         "a/.secret.typ", "build.typ"] {
                _ = try add(path, to: fixture, text: "")
            }
            let deep = Array(repeating: "d", count: 33).joined(separator: "/")
            _ = try add("\(deep)/too-deep.typ", to: fixture, text: "")
            let expected = ["A.typ", "Assets/logo.svg", "a.png", "a/nested.typ", "build.typ", "main.typ", "章节/正文.typ"]
            #expect(try ProjectStore.listFiles(in: root).map(\.relativePath) == expected)
            #expect(try ProjectStore.listFiles(in: root, limit: 3).map(\.relativePath) == Array(expected.prefix(3)))
            #expect(try ProjectStore.listFiles(in: root, limit: 0) == [])
            #expect(try ProjectStore.listFiles(in: root, limit: -1) == [])
        }
    }

    @Test func testSearchReadsOnlyBoundedValidTypstSources() throws {
        try withFixture { fixture, root in
            try Data([0xff, 0xff]).write(to: fixture.appendingPathComponent("0-invalid.typ"))
            _ = try add("1-large.typ", to: fixture, text: String(repeating: "x", count: 20))
            _ = try add("a.typ", to: fixture, text: "正文")
            _ = try add("b.TYP", to: fixture, text: "ok")
            _ = try add("nested/c.typ", to: fixture, text: "end")
            _ = try add(".hidden.typ", to: fixture, text: "skip")
            _ = try add("figure.svg", to: fixture, text: "skip")
            let results = try ProjectStore.sources(in: root, maxFileBytes: 10, maxTotalBytes: 10)
            #expect(results.map(\.path.relativePath) == ["a.typ", "b.TYP"])
            #expect(results.map(\.text) == ["正文", "ok"])
            #expect(try ProjectStore.sources(in: root, limit: 1, maxFileBytes: 10).map(\.path.relativePath) == ["a.typ"])
            #expect(try ProjectStore.sources(in: root, maxTotalBytes: 0) == [])
        }
    }

    @Test func testUTF8RoundTripAtomicSaveAndNoOpPreserveCorrectBytes() throws {
        try withFixture { fixture, root in
            let original = "\u{feff}你好，世界\r\n#let café = \"e\u{0301}\"\n\0"
            let changed = "\u{feff}更新 👋\r\n#let 值 = 5\n"
            let url = try add("文档/读我.typ", to: fixture, text: original)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: url.path)
            let path = try ProjectPath("文档/读我.typ")
            #expect(try ProjectStore.resolve(path, in: root).path == path.url(in: root).path)
            let snapshot = try ProjectStore.read(path, in: root)
            #expect(Array(snapshot.text.utf8) == Array(original.utf8))
            let inode = try attributes(url)[.systemFileNumber] as? NSNumber
            try ProjectStore.save(original, to: path, in: root, expected: snapshot)
            #expect((try attributes(url)[.systemFileNumber] as? NSNumber) == inode)

            let saved = try ProjectStore.save(changed, to: path, in: root, expected: snapshot)
            #expect(try Data(contentsOf: url) == Data(changed.utf8))
            #expect(Array(saved.text.utf8) == Array(changed.utf8))
            let savedAttributes = try attributes(url)
            #expect((savedAttributes[.systemFileNumber] as? NSNumber) != inode)
            #expect(((savedAttributes[.posixPermissions] as? NSNumber)?.intValue) == 0o640)
            try ProjectStore.save("again", to: path, in: root, expected: saved)
            #expect(try ProjectStore.read(path, in: root).text == "again")
            #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path) == ["读我.typ"])
        }
    }

    @Test func testSaveAcceptsMetadataOnlyChangesAndKeepsNewPermissions() throws {
        try withFixture { fixture, _ in
            let original = "\u{feff}= 旧标题\r\n"
            let edited = "\u{feff}= 新标题\r\n"
            let location = try add("文档/读我.typ", to: fixture, text: original)
            let project = try ProjectStore.open(location)
            let path = project.entry
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: location.path)
            let baseline = try ProjectStore.read(path, in: project.root)

            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: location.path)
            let saved = try ProjectStore.save(edited, to: path, in: project.root, expected: baseline)
            #expect(try Data(contentsOf: location) == Data(edited.utf8))
            #expect(try attributes(location)[.posixPermissions] as? Int == 0o640)
            try ProjectStore.save("再编辑\n", to: path, in: project.root, expected: saved)
            #expect(try ProjectStore.read(path, in: project.root).text == "再编辑\n")
            #expect(try FileManager.default.contentsOfDirectory(atPath: project.root.path) == [path.name])
        }
    }

    @Test func testNoOpSaveAfterTimestampChangeKeepsTheOriginalFile() throws {
        try withFixture { _, root in
            let path = try ProjectPath("读我.typ")
            let initial = try ProjectStore.create(path, in: root, text: "= 标题\n")
            let location = path.url(in: root)
            let inode = try attributes(location)[.systemFileNumber] as? NSNumber
            let touched = Date(timeIntervalSince1970: 1_700_000_000)
            try FileManager.default.setAttributes([.modificationDate: touched], ofItemAtPath: location.path)

            let checked = try ProjectStore.save(initial.text, to: path, in: root, expected: initial)
            let current = try attributes(location)
            #expect(current[.systemFileNumber] as? NSNumber == inode)
            #expect(current[.modificationDate] as? Date == touched)
            try ProjectStore.save("= 更新\n", to: path, in: root, expected: checked)
            #expect(try ProjectStore.read(path, in: root).text == "= 更新\n")
        }
    }

    @Test func testSaveRejectsDifferentBytesOnTheSameFileWithItsModificationTimeRestored() throws {
        try withFixture { fixture, root in
            let original = "= e\u{0301} é\n"
            let external = "= é e\u{0301}\n"
            let path = try ProjectPath("main.typ")
            let location = try add(path.relativePath, to: fixture, text: original)
            let originalDate = Date(timeIntervalSince1970: 1_700_000_000)
            let inode = try attributes(location)[.systemFileNumber] as? NSNumber
            try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: location.path)
            let baseline = try ProjectStore.read(path, in: root)

            // Same inode, byte count, apparent text, and mtime are not proof of unchanged contents.
            try Data(external.utf8).write(to: location)
            try FileManager.default.setAttributes([.modificationDate: originalDate], ofItemAtPath: location.path)
            let current = try attributes(location)
            #expect(current[.systemFileNumber] as? NSNumber == inode)
            #expect(current[.modificationDate] as? Date == originalDate)
            #expect(original == external && original.utf8.count == external.utf8.count)
            #expect(throws: ProjectStoreError.conflict(path)) {
                try ProjectStore.save("my edit", to: path, in: root, expected: baseline)
            }
            #expect(try Data(contentsOf: location) == Data(external.utf8))
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.path) == [path.name])
        }
    }

    @Test func testMalformedUTF8AndNonregularEntriesAreRejected() throws {
        try withFixture { fixture, root in
            let path = try ProjectPath("broken.typ")
            try Data([0xC0, 0xAF]).write(to: path.url(in: fixture))
            #expect(throws: ProjectStoreError.invalidUTF8(path)) { try ProjectStore.read(path, in: root) }
            let directory = try ProjectPath("not-a-file.typ")
            try FileManager.default.createDirectory(at: directory.url(in: fixture), withIntermediateDirectories: false)
            #expect(throws: ProjectStoreError.notRegularFile(directory.relativePath)) { try ProjectStore.read(directory, in: root) }
        }
    }

    @Test func testCreationIsExclusiveAndRejectsMissingParents() throws {
        try withFixture { fixture, root in
            let path = try ProjectPath("new.typ")
            let initial = try ProjectStore.create(path, in: root)
            #expect(initial.text == "")
            try ProjectStore.save("你好", to: path, in: root, expected: initial)
            #expect(throws: ProjectStoreError.alreadyExists(path)) { try ProjectStore.create(path, in: root, text: "replace") }
            #expect(try ProjectStore.read(path, in: root).text == "你好")
            #expect(throws: ProjectStoreError.notFound("missing")) { try ProjectStore.create(ProjectPath("missing/nested.typ"), in: root) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.path) == ["new.typ"])
        }
    }

    @Test func testStaleSnapshotDoesNotUndoInPlaceChangeOrSameBytesReplacement() throws {
        try withFixture { fixture, root in
            let path = try ProjectPath("main.typ")
            let location = try add(path.relativePath, to: fixture, text: "before")
            let initial = try ProjectStore.read(path, in: root)
            try Data("edited".utf8).write(to: location)  // Same length, in place.
            #expect(throws: ProjectStoreError.conflict(path)) { try ProjectStore.save("losing edit", to: path, in: root, expected: initial) }
            #expect(try ProjectStore.read(path, in: root).text == "edited")

            let fresh = try ProjectStore.read(path, in: root)
            try Data("edited".utf8).write(to: location, options: .atomic)
            #expect(throws: ProjectStoreError.conflict(path)) { try ProjectStore.save("losing edit", to: path, in: root, expected: fresh) }
            #expect(try ProjectStore.read(path, in: root).text == "edited")
            try FileManager.default.removeItem(at: location)
            #expect(throws: ProjectStoreError.conflict(path)) { try ProjectStore.save("recreate", to: path, in: root, expected: fresh) }
            #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.path) == [])
        }
    }

    @Test func testSnapshotMayNotBeAppliedToAnUnrelatedPathOrRoot() throws {
        try withFixture { _, root in
            let a = try ProjectPath("a.typ")
            let b = try ProjectPath("b.typ")
            let snapshot = try ProjectStore.create(a, in: root, text: "source")
            try ProjectStore.create(b, in: root, text: "target")
            #expect(throws: ProjectStoreError.conflict(b)) { try ProjectStore.save("misapplied", to: b, in: root, expected: snapshot) }
            try withFixture { _, otherRoot in
                try ProjectStore.create(a, in: otherRoot, text: "source")
                #expect(throws: ProjectStoreError.conflict(a)) { try ProjectStore.save("misapplied", to: a, in: otherRoot, expected: snapshot) }
            }
        }
    }

    @Test func testSymlinksAreNotTraversedOrOverwritten() throws {
        try withFixture { fixture, root in
            try withFixture { outside, _ in
                let fm = FileManager.default
                let external = try add("secret.typ", to: outside, text: "untouched")
                let link = try ProjectPath("linked.typ")
                try fm.createSymbolicLink(at: link.url(in: fixture), withDestinationURL: external)
                let linkedDirectory = fixture.appendingPathComponent("linked-dir", isDirectory: true)
                try fm.createSymbolicLink(at: linkedDirectory, withDestinationURL: outside)
                let nested = try ProjectPath("linked-dir/secret.typ")
                let nestedCreate = try ProjectPath("linked-dir/new.typ")
                for blocked in [link, nested] {
                    #expect(throws: ProjectStoreError.symlink(blocked == link ? link.relativePath : "linked-dir")) { try ProjectStore.read(blocked, in: root) }
                    #expect(throws: ProjectStoreError.symlink(blocked == link ? link.relativePath : "linked-dir")) { try ProjectStore.resolve(blocked, in: root) }
                }
                #expect(throws: ProjectStoreError.symlink(link.url(in: fixture).path)) { try ProjectStore.open(link.url(in: fixture)) }
                #expect(throws: ProjectStoreError.symlink(linkedDirectory.path)) { try ProjectStore.canonicalRoot(linkedDirectory) }
                #expect(throws: ProjectStoreError.symlink("linked-dir")) { try ProjectStore.create(nestedCreate, in: root) }
                #expect(throws: ProjectStoreError.alreadyExists(link)) { try ProjectStore.create(link, in: root) }
                #expect(try ProjectStore.listFiles(in: root) == [])
                #expect(try ProjectStore.sources(in: root) == [])
                #expect(try fm.contentsOfDirectory(atPath: outside.path) == ["secret.typ"])
                #expect(try String(contentsOf: external, encoding: .utf8) == "untouched")
            }
        }
    }

    @Test func testSaveRejectsLinkSubstitutedForFileOrParent() throws {
        try withFixture { fixture, root in
            try withFixture { outside, _ in
                let fm = FileManager.default
                let outsideFile = try add("main.typ", to: outside, text: "untouched")
                let path = try ProjectPath("nested/main.typ")
                let local = try add(path.relativePath, to: fixture, text: "original")
                let revision = try ProjectStore.read(path, in: root)
                try fm.removeItem(at: local)
                try fm.createSymbolicLink(at: local, withDestinationURL: outsideFile)
                #expect(throws: ProjectStoreError.symlink(path.relativePath)) {
                    try ProjectStore.save("no", to: path, in: root, expected: revision)
                }
                let parent = local.deletingLastPathComponent()
                try fm.removeItem(at: parent)
                try fm.createSymbolicLink(at: parent, withDestinationURL: outside)
                #expect(throws: ProjectStoreError.symlink("nested")) {
                    try ProjectStore.save("no", to: path, in: root, expected: revision)
                }
                #expect(try String(contentsOf: outsideFile, encoding: .utf8) == "untouched")
            }
        }
    }

    private func withFixture(_ operation: (URL, URL) throws -> Void) throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("quillframe-tests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        try operation(folder, ProjectStore.canonicalRoot(folder))
    }

    private func add(_ path: String, to root: URL, text: String) throws -> URL {
        let url = try ProjectPath(path).url(in: root)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
        return url
    }

    private func attributes(_ url: URL) throws -> [FileAttributeKey: Any] {
        try FileManager.default.attributesOfItem(atPath: url.path)
    }
}
