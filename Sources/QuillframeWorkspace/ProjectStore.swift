import Foundation

/// A nonempty, slash-separated path relative to a project root.
public struct ProjectPath: Hashable, Sendable, CustomStringConvertible {
    public let relativePath: String
    fileprivate let components: [String]

    public init(_ relativePath: String) throws {
        // POSIX separators are bytes, not Swift graphemes (a slash may precede a combining mark).
        let components = relativePath.utf8.split(separator: 47, omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard !relativePath.utf8.contains(0), !relativePath.utf8.contains(92),
              !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
            throw ProjectStoreError.invalidPath(relativePath)
        }
        self.relativePath = relativePath
        self.components = components
    }

    public var name: String { components[components.count - 1] }
    public var isTypst: Bool { name.lowercased().hasSuffix(".typ") }
    public var description: String { relativePath }

    /// A locator for display or passing to another tool. Use the store for file I/O.
    public func url(in root: URL) -> URL {
        components.enumerated().reduce(root) { url, pair in
            url.appendingPathComponent(pair.element, isDirectory: pair.offset < components.count - 1)
        }
    }

    // Filesystems that distinguish canonically equivalent Unicode names still need unique paths.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.relativePath.utf8.elementsEqual(rhs.relativePath.utf8)
    }

    public func hash(into hasher: inout Hasher) {
        for byte in relativePath.utf8 { hasher.combine(byte) }
    }
}

public struct TypstProject: Equatable, Sendable {
    /// Pass this canonical directory to the other `ProjectStore` operations.
    public let root: URL
    public let entry: ProjectPath

    /// Use with the canonical root and path of a just-created or saved source.
    public init(root: URL, entry: ProjectPath) {
        self.root = root
        self.entry = entry
    }
}

/// The text and on-disk revision from a read, creation, or successful save.
public struct FileSnapshot: Equatable, Sendable {
    public let path: ProjectPath
    public let text: String
    fileprivate let rootIdentity: FileIdentity
    fileprivate let version: FileVersion

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.path == rhs.path && lhs.rootIdentity == rhs.rootIdentity && lhs.version == rhs.version &&
            lhs.text.utf8.elementsEqual(rhs.text.utf8)
    }
}

public struct ProjectSource: Equatable, Sendable {
    public let path: ProjectPath
    public let text: String
}

public enum ProjectStoreError: LocalizedError, Equatable, Sendable {
    case invalidPath(String)
    case invalidSelection
    case unsupportedEntry(String)
    case missingEntry(URL)
    case notFound(String)
    case symlink(String)
    case notDirectory(String)
    case notRegularFile(String)
    case invalidUTF8(ProjectPath)
    case fileTooLarge(ProjectPath, maxBytes: Int)
    case scanLimitExceeded(Int)
    case alreadyExists(ProjectPath)
    case conflict(ProjectPath)
    case changedSelection(URL)
    case io(operation: String, path: String, code: Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidPath(let path): return "Enter a file path relative to the project, without empty, ‘.’, or ‘..’ components: ‘\(path)’."
        case .invalidSelection: return "Choose a local .typ file or project folder."
        case .unsupportedEntry(let name): return "‘\(name)’ is not a Typst (.typ) file. Choose a .typ file or its project folder."
        case .missingEntry(let root): return "No Typst (.typ) file was found at the top level of ‘\(root.lastPathComponent)’. Choose a .typ file directly, or add main.typ."
        case .notFound(let path): return "‘\(path)’ no longer exists."
        case .symlink(let path): return "‘\(path)’ is a symbolic link. Choose a file or folder directly instead."
        case .notDirectory(let path): return "‘\(path)’ is not a folder."
        case .notRegularFile(let path): return "‘\(path)’ is not a regular file."
        case .invalidUTF8(let path): return "‘\(path)’ is not valid UTF-8 text."
        case .fileTooLarge(let path, let maxBytes): return "‘\(path)’ exceeds the \(ByteCountFormatter.string(fromByteCount: Int64(maxBytes), countStyle: .file)) text size limit."
        case .scanLimitExceeded(let limit): return "The project contains more than \(limit) directory entries. Open a smaller project folder."
        case .alreadyExists(let path): return "‘\(path)’ already exists. Choose a different name."
        case .conflict(let path): return "‘\(path)’ changed on disk. Reload it before saving, or keep your edits in a different file."
        case .changedSelection(let url): return "‘\(url.lastPathComponent)’ changed while opening. Choose it again."
        case .io(let operation, let path, let code): return "Could not \(operation) ‘\(path)’: \(String(cString: strerror(code)))."
        }
    }
}

/// Synchronous local filesystem operations for a project. Run scans and reads off the UI thread.
/// All I/O after project selection requires a canonical root and uses no-follow directory handles.
public enum ProjectStore {
    private static let maxTextBytes = 16 * 1_024 * 1_024
    private static let maxListedFiles = 2_000
    private static let maxVisitedEntries = 20_000
    private static let maxScanDepth = 32

    /// Opens a real project folder, or a .typ file whose containing folder becomes the project.
    /// Folder entry selection prefers main.typ, then the first top-level .typ file in UTF-8 order.
    public static func open(_ selection: URL) throws -> TypstProject {
        let path = try localPath(selection)
        let selected = try inspectPath(path)
        if selected.isDirectory {
            let (root, directory) = try canonicalDirectory(path, expected: selected, selection: selection)
            var budget = maxVisitedEntries
            let entries = try listDirectory(directory, label: root.path, budget: &budget)
            let candidates = entries.lazy.filter { !$0.isDirectory && $0.name.lowercased().hasSuffix(".typ") }
            if let entry = candidates.first(where: { $0.name == "main.typ" }) ?? candidates.first {
                return TypstProject(root: root, entry: try ProjectPath(entry.name))
            }
            throw ProjectStoreError.missingEntry(root)
        }
        guard selected.isRegular else { throw ProjectStoreError.notRegularFile(path) }
        let (rawParent, name) = try splitAbsoluteFile(path)
        let entry = try ProjectPath(name)
        guard entry.isTypst else { throw ProjectStoreError.unsupportedEntry(name) }
        let parent = try inspectPath(rawParent, allowSymlink: true)
        let (root, directory) = try canonicalDirectory(rawParent, expected: parent, selection: selection)
        let file = try openFile(entry, in: directory)
        guard file.identity == FileIdentity(selected) else { throw ProjectStoreError.changedSelection(selection) }
        // A case- or normalization-insensitive filesystem may resolve an alternate spelling.
        let actualName = try splitAbsoluteFile(file.fileSystemPath(label: path)).name
        let actual = try inspect(actualName, in: directory)
        guard FileIdentity(actual) == file.identity else { throw ProjectStoreError.changedSelection(selection) }
        return TypstProject(root: root, entry: try ProjectPath(actualName))
    }

    /// Canonicalizes a selected folder even if it does not yet contain a .typ entry.
    public static func canonicalRoot(_ selection: URL) throws -> URL {
        let path = try localPath(selection)
        return try canonicalDirectory(path, expected: inspectPath(path), selection: selection).0
    }

    /// Returns up to `limit` regular project files in relative path order. Hidden entries, build
    /// folders, symlinks and trees deeper than 32 levels are skipped. `limit` is capped at 2,000.
    public static func listFiles(in root: URL, limit: Int = 2_000) throws -> [ProjectPath] {
        let directory = try openRoot(root)
        return try listFiles(in: directory, limit: min(max(0, limit), maxListedFiles), onlyTypst: false)
    }

    /// Verifies that a locator names an existing regular file under the root at the time of the call.
    public static func resolve(_ path: ProjectPath, in root: URL) throws -> URL {
        let directory = try openRoot(root)
        let parent = try parentDirectory(for: path, in: directory)
        let info = try inspect(path.name, in: parent, label: path.relativePath)
        guard info.isRegular else { throw ProjectStoreError.notRegularFile(path.relativePath) }
        return path.url(in: root)
    }

    /// Reads a regular file as strict UTF-8, bounded to 16 MiB. The text preserves line endings and BOMs.
    public static func read(_ path: ProjectPath, in root: URL) throws -> FileSnapshot {
        let directory = try openRoot(root)
        let parent = try parentDirectory(for: path, in: directory)
        let file = try openFile(path, in: parent)
        let (data, version) = try readBytes(file, at: path, in: parent, maxBytes: maxTextBytes)
        guard let text = String(exactUTF8: data) else { throw ProjectStoreError.invalidUTF8(path) }
        return FileSnapshot(path: path, text: text, rootIdentity: directory.identity, version: version)
    }

    /// Saves via same-directory atomic replacement. A stale revision is never knowingly replaced.
    /// An advisory lock serializes store writers. Uncooperative external writers can still race the
    /// final check and rename: macOS does not expose a conditional rename against a file revision.
    @discardableResult
    public static func save(_ text: String, to path: ProjectPath, in root: URL, expected: FileSnapshot) throws -> FileSnapshot {
        let directory = try openRoot(root)
        guard path == expected.path, directory.identity == expected.rootIdentity else {
            throw ProjectStoreError.conflict(path)
        }
        let parent = try parentDirectory(for: path, in: directory)
        let file: Descriptor
        do { file = try openFile(path, in: parent) }
        catch ProjectStoreError.notFound { throw ProjectStoreError.conflict(path) }
        defer { withExtendedLifetime(file) {} }  // Keep the inode lock until after publication.
        if flock(file.fd, LOCK_EX | LOCK_NB) == -1 {
            let code = errno
            if code == EWOULDBLOCK { throw ProjectStoreError.conflict(path) }
            guard code == ENOTSUP || code == EOPNOTSUPP || code == ENOSYS else {
                throw ProjectStoreError.io(operation: "lock", path: path.relativePath, code: code)
            }
        }
        let original = try file.stat(label: path.relativePath)
        let originalVersion = FileVersion(original)
        // Metadata can change without an edit. Require the same file and exact baseline bytes,
        // while still checking that the full revision stays stable throughout this save.
        guard originalVersion.identity == expected.version.identity,
              originalVersion.size == expected.version.size else { throw ProjectStoreError.conflict(path) }
        let noChange = text.utf8.elementsEqual(expected.text.utf8)
        let staged = noChange ? nil : try TemporaryFile(parent: parent, path: path, text: text, original: (file, original))
        let (bytes, version) = try readBytes(file, at: path, in: parent, maxBytes: maxTextBytes)
        guard version == originalVersion, expected.text.utf8.elementsEqual(bytes) else {
            throw ProjectStoreError.conflict(path)
        }
        try verifyParent(parent, directory: directory, root: root, path: path)
        if let staged { return try publish(staged, as: path, text: text, root: directory, replacing: version) }
        guard try currentVersion(at: path, in: parent) == version else { throw ProjectStoreError.conflict(path) }
        return FileSnapshot(path: path, text: text, rootIdentity: directory.identity, version: version)
    }

    /// Creates a file within an existing project folder, without ever replacing an existing name.
    @discardableResult
    public static func create(_ path: ProjectPath, in root: URL, text: String = "") throws -> FileSnapshot {
        let directory = try openRoot(root)
        let parent = try parentDirectory(for: path, in: directory)
        let staged = try TemporaryFile(parent: parent, path: path, text: text, original: nil)
        try verifyParent(parent, directory: directory, root: root, path: path)
        return try publish(staged, as: path, text: text, root: directory, replacing: nil)
    }

    /// Finds bounded, readable UTF-8 Typst sources for search. Oversized, invalid, or concurrently
    /// removed sources are skipped; both individual reads and total bytes attempted are capped.
    public static func sources(
        in root: URL,
        limit: Int = 250,
        maxFileBytes: Int = 512 * 1_024,
        maxTotalBytes: Int = 8 * 1_024 * 1_024
    ) throws -> [ProjectSource] {
        let directory = try openRoot(root)
        let limit = min(max(0, limit), maxListedFiles)
        var remaining = min(max(0, maxTotalBytes), 32 * 1_024 * 1_024)
        let maxFileBytes = min(max(0, maxFileBytes), maxTextBytes)
        guard limit > 0, remaining > 0 else { return [] }
        let candidates = try listFiles(in: directory, limit: maxListedFiles, onlyTypst: true)
        var result: [ProjectSource] = []
        for path in candidates {
            if result.count == limit || remaining == 0 { break }
            guard let parent = try? parentDirectory(for: path, in: directory),
                  let file = try? openFile(path, in: parent),
                  let info = try? file.stat(label: path.relativePath),
                  info.st_size >= 0, info.st_size <= min(remaining, maxFileBytes) else { continue }
            let size = Int(info.st_size)
            remaining -= size
            guard let (data, _) = try? readBytes(file, at: path, in: parent, maxBytes: size),
                  let text = String(exactUTF8: data) else { continue }
            result.append(ProjectSource(path: path, text: text))
        }
        return result
    }
}

private struct FileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let generation: UInt32

    init(_ stat: stat) {
        device = stat.st_dev
        inode = stat.st_ino
        generation = stat.st_gen
    }
}

private struct FileVersion: Equatable, Sendable {
    let identity: FileIdentity
    let size: off_t
    let modificationSeconds: Int
    let modificationNanoseconds: Int
    let changeSeconds: Int
    let changeNanoseconds: Int

    init(_ stat: stat) {
        identity = FileIdentity(stat)
        size = stat.st_size
        modificationSeconds = stat.st_mtimespec.tv_sec
        modificationNanoseconds = stat.st_mtimespec.tv_nsec
        changeSeconds = stat.st_ctimespec.tv_sec
        changeNanoseconds = stat.st_ctimespec.tv_nsec
    }
}

private extension stat {
    var isDirectory: Bool { st_mode & S_IFMT == S_IFDIR }
    var isRegular: Bool { st_mode & S_IFMT == S_IFREG }
    var isSymlink: Bool { st_mode & S_IFMT == S_IFLNK }
}

private final class Descriptor {
    let fd: Int32
    let identity: FileIdentity

    init(taking fd: Int32, label: String) throws {
        var info = Foundation.stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw ProjectStoreError.io(operation: "inspect", path: label, code: code)
        }
        self.fd = fd
        self.identity = FileIdentity(info)
    }

    deinit { close(fd) }

    func stat(label: String) throws -> stat {
        var info = Foundation.stat()
        guard fstat(fd, &info) == 0 else {
            throw ProjectStoreError.io(operation: "inspect", path: label, code: errno)
        }
        return info
    }

    func fileSystemPath(label: String) throws -> String {
        var bytes = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let code = bytes.withUnsafeMutableBytes { fcntl(fd, F_GETPATH, $0.baseAddress!) }
        guard code == 0 else { throw ProjectStoreError.io(operation: "resolve", path: label, code: errno) }
        guard let path = bytes.withUnsafeBufferPointer({ String(validatingUTF8: $0.baseAddress!) }) else {
            throw ProjectStoreError.invalidSelection
        }
        return path
    }
}

private extension String {
    init?<Bytes: Collection>(exactUTF8 bytes: Bytes) where Bytes.Element == UInt8 {
        let decoded = String(decoding: bytes, as: UTF8.self)
        // `String(data:encoding:)` strips a BOM, and `String(decoding:)` repairs malformed UTF-8.
        // Check the exact bytes to keep BOMs without accepting those repairs on macOS 14.
        guard decoded.utf8.elementsEqual(bytes) else { return nil }
        self = decoded
    }
}

private extension ProjectStore {
    struct DirectoryEntry {
        let name: String
        let isDirectory: Bool
        var sortKey: String { isDirectory ? name + "/" : name }
    }

    static func localPath(_ url: URL) throws -> String {
        guard url.isFileURL, url.host == nil || url.host?.lowercased() == "localhost" else {
            throw ProjectStoreError.invalidSelection
        }
        var bytes = url.path.utf8[...]
        guard bytes.first == 47, !bytes.contains(0) else { throw ProjectStoreError.invalidSelection }
        while bytes.count > 1 && bytes.last == 47 { bytes = bytes.dropLast() }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func splitAbsoluteFile(_ path: String) throws -> (parent: String, name: String) {
        let bytes = path.utf8
        guard let slash = bytes.lastIndex(of: 47) else { throw ProjectStoreError.invalidSelection }
        return (
            slash == bytes.startIndex ? "/" : String(decoding: bytes[..<slash], as: UTF8.self),
            String(decoding: bytes[bytes.index(after: slash)...], as: UTF8.self)
        )
    }

    static func inspectPath(_ path: String, allowSymlink: Bool = false) throws -> stat {
        var info = stat()
        let result = allowSymlink ? stat(path, &info) : lstat(path, &info)
        guard result == 0 else { throw inspectionError(path, code: errno) }
        if info.isSymlink { throw ProjectStoreError.symlink(path) }
        return info
    }

    static func canonicalDirectory(_ path: String, expected: stat, selection: URL) throws -> (URL, Descriptor) {
        guard expected.isDirectory else { throw ProjectStoreError.notDirectory(path) }
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let resolved = buffer.withUnsafeMutableBufferPointer { realpath(path, $0.baseAddress) != nil }
        guard resolved else { throw inspectionError(path, code: errno) }
        let url = URL(fileURLWithFileSystemRepresentation: buffer, isDirectory: true, relativeTo: nil)
        let directory = try openRoot(url)
        guard directory.identity == FileIdentity(expected) else { throw ProjectStoreError.changedSelection(selection) }
        return (url, directory)
    }

    static func openRoot(_ root: URL) throws -> Descriptor {
        let path = try localPath(root)
        let fd = Darwin.open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw ProjectStoreError.io(operation: "open", path: "/", code: errno) }
        var directory = try Descriptor(taking: fd, label: "/")
        var label = ""
        for bytes in path.utf8.split(separator: 47) {
            let name = String(decoding: bytes, as: UTF8.self)
            guard name != ".", name != ".." else { throw ProjectStoreError.invalidSelection }
            label += "/" + name
            directory = try openDirectory(name, in: directory, label: label)
        }
        return directory
    }

    static func parentDirectory(for path: ProjectPath, in root: Descriptor) throws -> Descriptor {
        var directory = root
        var label = ""
        for name in path.components.dropLast() {
            label += label.isEmpty ? name : "/" + name
            directory = try openDirectory(name, in: directory, label: label)
        }
        return directory
    }

    static func openDirectory(_ name: String, in parent: Descriptor, label: String) throws -> Descriptor {
        let fd = openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 { return try Descriptor(taking: fd, label: label) }
        let code = errno
        // O_DIRECTORY may report ENOTDIR instead of ELOOP for a symlink.
        if code == ENOTDIR { _ = try inspect(name, in: parent, label: label) }
        throw inspectionError(label, code: code)
    }

    static func verifyParent(_ parent: Descriptor, directory: Descriptor, root: URL, path: ProjectPath) throws {
        let currentRoot = try openRoot(root)
        let currentParent = try parentDirectory(for: path, in: currentRoot)
        guard currentRoot.identity == directory.identity, currentParent.identity == parent.identity else {
            throw ProjectStoreError.conflict(path)
        }
    }

    static func inspect(_ name: String, in parent: Descriptor, label: String? = nil) throws -> stat {
        let label = label ?? name
        var info = stat()
        guard fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw inspectionError(label, code: errno)
        }
        guard !info.isSymlink else { throw ProjectStoreError.symlink(label) }
        return info
    }

    static func inspectionError(_ label: String, code: Int32) -> ProjectStoreError {
        switch code {
        case ENOENT: return .notFound(label)
        case ELOOP: return .symlink(label)
        case ENOTDIR: return .notDirectory(label)
        default: return .io(operation: "access", path: label, code: code)
        }
    }

    static func openFile(_ path: ProjectPath, in parent: Descriptor) throws -> Descriptor {
        let entry = try inspect(path.name, in: parent, label: path.relativePath)
        guard entry.isRegular else { throw ProjectStoreError.notRegularFile(path.relativePath) }
        let fd = openat(parent.fd, path.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw inspectionError(path.relativePath, code: errno) }
        let file = try Descriptor(taking: fd, label: path.relativePath)
        guard file.identity == FileIdentity(entry) else { throw ProjectStoreError.conflict(path) }
        return file
    }

    static func currentVersion(at path: ProjectPath, in parent: Descriptor) throws -> FileVersion {
        do { return FileVersion(try inspect(path.name, in: parent, label: path.relativePath)) }
        catch ProjectStoreError.notFound { throw ProjectStoreError.conflict(path) }
    }

    static func readBytes(_ file: Descriptor, at path: ProjectPath, in parent: Descriptor, maxBytes: Int) throws -> (Data, FileVersion) {
        let info = try file.stat(label: path.relativePath)
        guard info.isRegular else { throw ProjectStoreError.notRegularFile(path.relativePath) }
        guard info.st_size >= 0, info.st_size <= maxBytes else {
            throw ProjectStoreError.fileTooLarge(path, maxBytes: maxBytes)
        }
        let version = FileVersion(info)
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        let readLimit = maxBytes + 1  // Detect a file that grows during the bounded read.
        var buffer = [UInt8](repeating: 0, count: min(readLimit, 64 * 1_024))
        while data.count < readLimit {
            let count = min(buffer.count, readLimit - data.count)
            let length = buffer.withUnsafeMutableBytes { Darwin.read(file.fd, $0.baseAddress, count) }
            if length == 0 { break }
            if length < 0 {
                let code = errno
                if code == EINTR { continue }
                throw ProjectStoreError.io(operation: "read", path: path.relativePath, code: code)
            }
            data.append(contentsOf: buffer.prefix(length))
        }
        guard data.count == version.size, try FileVersion(file.stat(label: path.relativePath)) == version,
              try currentVersion(at: path, in: parent) == version else { throw ProjectStoreError.conflict(path) }
        return (data, version)
    }

    static func listDirectory(_ directory: Descriptor, label: String, budget: inout Int) throws -> [DirectoryEntry] {
        // fdopendir owns its fd; use a fresh open description, not a dup that shares its offset.
        let fd = openat(directory.fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw inspectionError(label, code: errno) }
        guard let stream = fdopendir(fd) else {
            let code = errno
            close(fd)
            throw ProjectStoreError.io(operation: "list", path: label, code: code)
        }
        defer { closedir(stream) }
        var entries: [DirectoryEntry] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw ProjectStoreError.io(operation: "list", path: label, code: errno) }
                break
            }
            let length = Int(item.pointee.d_namlen)
            let name = withUnsafeBytes(of: &item.pointee.d_name) { String(exactUTF8: $0.prefix(length)) }
            if name == "." || name == ".." { continue }
            guard budget > 0 else { throw ProjectStoreError.scanLimitExceeded(maxVisitedEntries) }
            budget -= 1
            guard let name, name.utf8.first != 46, !name.utf8.contains(92) else { continue }
            guard let info = try? inspect(name, in: directory), info.st_flags & UInt32(UF_HIDDEN) == 0 else { continue }
            if info.isRegular || (info.isDirectory && name.lowercased() != "build") {
                entries.append(DirectoryEntry(name: name, isDirectory: info.isDirectory))
            }
        }
        return entries.sorted { $0.sortKey.utf8.lexicographicallyPrecedes($1.sortKey.utf8) }
    }

    static func listFiles(in root: Descriptor, limit: Int, onlyTypst: Bool) throws -> [ProjectPath] {
        guard limit > 0 else { return [] }
        var result: [ProjectPath] = []
        var budget = maxVisitedEntries
        func visit(_ directory: Descriptor, prefix: String, depth: Int) throws {
            for entry in try listDirectory(directory, label: prefix.isEmpty ? "project" : prefix, budget: &budget) {
                if result.count == limit { break }
                let path = prefix + entry.name
                if entry.isDirectory {
                    guard depth < maxScanDepth, let child = try? openDirectory(entry.name, in: directory, label: path) else { continue }
                    try visit(child, prefix: path + "/", depth: depth + 1)
                } else if let file = try? ProjectPath(path), !onlyTypst || file.isTypst {
                    result.append(file)
                }
            }
        }
        try visit(root, prefix: "", depth: 0)
        return result
    }

    final class TemporaryFile {
        let file: Descriptor
        let parent: Descriptor
        let name: String
        var published = false

        init(parent: Descriptor, path: ProjectPath, text: String, original: (Descriptor, stat)?) throws {
            guard text.utf8.count <= maxTextBytes else {
                throw ProjectStoreError.fileTooLarge(path, maxBytes: maxTextBytes)
            }
            self.parent = parent
            name = ".quillframe-\(UUID().uuidString).tmp"
            let fd = openat(parent.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard fd >= 0 else { throw ProjectStoreError.io(operation: "stage edits to", path: path.relativePath, code: errno) }
            do { file = try Descriptor(taking: fd, label: path.relativePath) }
            catch { unlinkat(parent.fd, name, 0); throw error }
            try Data(text.utf8).withUnsafeBytes { buffer in
                var offset = 0
                while offset < buffer.count {
                    let written = Darwin.write(fd, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                    if written == -1, errno == EINTR { continue }
                    guard written > 0 else {
                        throw ProjectStoreError.io(operation: "write", path: path.relativePath, code: written == 0 ? EIO : errno)
                    }
                    offset += written
                }
            }
            if let (originalFile, info) = original {
                guard fchmod(fd, info.st_mode & 0o777) == 0,
                      fcopyfile(originalFile.fd, fd, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR)) == 0 else {
                    throw ProjectStoreError.io(operation: "preserve metadata for", path: path.relativePath, code: errno)
                }
            }
            guard fsync(fd) == 0 else { throw ProjectStoreError.io(operation: "sync", path: path.relativePath, code: errno) }
        }

        deinit {
            if !published, let info = try? ProjectStore.inspect(name, in: parent), FileIdentity(info) == file.identity {
                unlinkat(parent.fd, name, 0)
            }
        }
    }

    static func publish(_ staged: TemporaryFile, as path: ProjectPath, text: String, root: Descriptor, replacing expected: FileVersion?) throws -> FileSnapshot {
        let fd = staged.parent.fd
        let before = try staged.file.stat(label: path.relativePath)
        let current = try inspect(staged.name, in: staged.parent)
        guard FileVersion(current) == FileVersion(before) else { throw ProjectStoreError.conflict(path) }
        let result: Int32
        if let expected {
            guard try currentVersion(at: path, in: staged.parent) == expected else { throw ProjectStoreError.conflict(path) }
            result = renameat(fd, staged.name, fd, path.name)
        } else {
            result = renameatx_np(fd, staged.name, fd, path.name, UInt32(RENAME_EXCL))
        }
        guard result == 0 else {
            let code = errno
            if expected == nil, code == EEXIST { throw ProjectStoreError.alreadyExists(path) }
            throw ProjectStoreError.io(operation: expected == nil ? "create" : "save", path: path.relativePath, code: code)
        }
        staged.published = true
        let version = FileVersion((try? staged.file.stat(label: path.relativePath)) ?? before)
        return FileSnapshot(path: path, text: text, rootIdentity: root.identity, version: version)
    }
}
