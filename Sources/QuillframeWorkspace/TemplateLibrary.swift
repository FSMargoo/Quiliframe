import Darwin
import Foundation

/// An independent, saved copy of a single Typst source file.
public struct SavedTemplate: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let filename: String
    public let source: String
}

/// A local library of self-contained templates. Call these synchronous operations off the UI thread.
/// Only the selected source is copied; project files it refers to are not imported.
public struct TemplateLibrary: Sendable {
    static let maxTemplates = 100
    static let maxSourceBytes = 512 * 1_024
    private static let maxDirectoryEntries = 2_000
    // JSON escapes can expand a single byte (e.g. a NUL) to six bytes.
    private static let maxRecordBytes = 6 * maxSourceBytes + 8_192

    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Returns templates in filename order (UTF-8 bytes), then UUID order. Missing libraries are
    /// empty; damaged or unrelated entries are left untouched and do not hide healthy templates.
    public func list() throws -> [SavedTemplate] {
        try Self.report("load personal templates") {
            try withDirectory { folder in
                try Self.recordIDs(in: folder).compactMap { id in
                    try? Self.load(id, in: folder)
                }.sorted { lhs, rhs in
                    if lhs.filename.utf8.elementsEqual(rhs.filename.utf8) {
                        return lhs.id.uuidString < rhs.id.uuidString
                    }
                    return lhs.filename.utf8.lexicographicallyPrecedes(rhs.filename.utf8)
                }
            } ?? []
        }
    }

    @discardableResult
    public func add(from url: URL) throws -> SavedTemplate {
        guard Self.localPath(url) != nil else { throw TemplateLibraryError.invalidSelection }
        let filename = url.lastPathComponent
        guard Self.hasTypstExtension(filename) else { throw TemplateLibraryError.unsupportedFile(filename) }
        guard Self.isSafeBasename(filename) else { throw TemplateLibraryError.invalidFilename }

        let source = try Self.report("read ‘\(filename)’") {
            // The parent can be a macOS path alias (e.g. /var). Do not follow links in its leaf.
            let parent = open(url.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard parent >= 0 else { throw SystemFailure(errno) }
            defer { close(parent) }
            let bytes = try Self.read(filename, in: parent, limit: Self.maxSourceBytes)
            let text = String(decoding: bytes, as: UTF8.self)
            // Reject repaired UTF-8 without stripping a valid BOM or changing line endings.
            guard text.utf8.elementsEqual(bytes) else { throw TemplateLibraryError.invalidUTF8(filename) }
            return text
        }

        let template = SavedTemplate(id: UUID(), filename: filename, source: source)
        return try Self.report("save personal template ‘\(filename)’") {
            try withDirectory(create: true) { folder in
                guard try Self.recordIDs(in: folder).count < Self.maxTemplates else {
                    throw TemplateLibraryError.libraryFull(Self.maxTemplates)
                }
                let bytes = try JSONEncoder().encode(Record(filename: filename, source: source))
                try Self.publish(bytes, as: Self.recordName(template.id), in: folder)
            }
            return template
        }
    }

    /// Deletes only the library copy. A missing ID is a no-op.
    public func remove(_ id: UUID) throws {
        try Self.report("remove the personal template") {
            _ = try withDirectory(write: true) { folder in
                // Unlike a recursive removal, unlinkat cannot remove a directory or follow a link.
                if unlinkat(folder, Self.recordName(id), 0) == -1 {
                    let code = errno
                    if code != ENOENT { throw SystemFailure(code) }
                }
            }
        }
    }
}

private extension TemplateLibrary {
    struct Record: Codable {
        let filename: String
        let source: String
    }

    // Serialize capacity checks and publication across library instances and app processes.
    func withDirectory<T>(create: Bool = false, write: Bool = false, _ action: (Int32) throws -> T) throws -> T? {
        guard let path = Self.localPath(directory) else { throw TemplateLibraryError.invalidDirectory }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var folder = open(path, flags)
        if folder < 0 {
            let code = errno
            guard code == ENOENT else { throw SystemFailure(code) }
            guard create else { return nil }
            try FileManager.default.createDirectory(at: directory.deletingLastPathComponent(), withIntermediateDirectories: true)
            if mkdir(path, 0o700) == -1 {
                let code = errno
                if code != EEXIST { throw SystemFailure(code) }
            }
            folder = open(path, flags)
            guard folder >= 0 else { throw SystemFailure(errno) }
        }
        defer { close(folder) }
        while flock(folder, create || write ? LOCK_EX : LOCK_SH) == -1 {
            let code = errno
            if code != EINTR { throw SystemFailure(code) }
        }
        return try action(folder)
    }

    static func localPath(_ url: URL) -> String? {
        guard url.isFileURL, url.host == nil || url.host?.lowercased() == "localhost" else { return nil }
        let path = url.path
        return path.utf8.first == 47 && !path.utf8.contains(0) ? path : nil
    }

    static func hasTypstExtension(_ name: String) -> Bool { name.lowercased().hasSuffix(".typ") }

    static func isSafeBasename(_ name: String) -> Bool {
        let bytes = name.utf8
        // Require a nonempty stem and no path separators or control characters.
        return bytes.count > 4 && bytes.count <= NAME_MAX
            && !bytes.contains { $0 < 32 || $0 == 47 || $0 == 58 || $0 == 92 || $0 == 127 }
    }

    static func recordName(_ id: UUID) -> String { id.uuidString + ".json" }

    static func recordIDs(in folder: Int32) throws -> [UUID] {
        // Use an independent open description so enumeration doesn't change the locked handle's offset.
        let fd = openat(folder, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw SystemFailure(errno) }
        guard let stream = fdopendir(fd) else {
            let failure = SystemFailure(errno)
            close(fd)
            throw failure
        }
        defer { closedir(stream) }

        var visited = 0
        var ids: [UUID] = []
        while true {
            errno = 0
            guard let item = readdir(stream) else {
                if errno != 0 { throw SystemFailure(errno) }
                return ids
            }
            visited += 1
            guard visited <= maxDirectoryEntries else { throw TemplateLibraryError.scanLimit }
            // A canonical UUID plus .json is always exactly 41 ASCII bytes.
            guard item.pointee.d_namlen == 41 else { continue }
            let name = withUnsafeBytes(of: &item.pointee.d_name) { String(decoding: $0.prefix(41), as: UTF8.self) }
            guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))), name == recordName(id) else { continue }
            guard ids.count < maxTemplates else { throw TemplateLibraryError.scanLimit }
            ids.append(id)
        }
    }

    static func load(_ id: UUID, in folder: Int32) throws -> SavedTemplate? {
        let bytes = try read(recordName(id), in: folder, limit: maxRecordBytes)
        let record = try JSONDecoder().decode(Record.self, from: bytes)
        guard isSafeBasename(record.filename), hasTypstExtension(record.filename), record.source.utf8.count <= maxSourceBytes else {
            return nil
        }
        return SavedTemplate(id: id, filename: record.filename, source: record.source)
    }

    static func read(_ name: String, in folder: Int32, limit: Int) throws -> Data {
        var selected = stat()
        guard fstatat(folder, name, &selected, AT_SYMLINK_NOFOLLOW) == 0 else { throw SystemFailure(errno) }
        guard selected.st_mode & S_IFMT == S_IFREG else { throw TemplateLibraryError.notRegularFile(name) }
        let fd = openat(folder, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw SystemFailure(errno) }
        defer { close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0 else { throw SystemFailure(errno) }
        guard before.st_mode & S_IFMT == S_IFREG, sameRevision(selected, before) else {
            throw TemplateLibraryError.fileChanged(name)
        }
        guard before.st_size >= 0, before.st_size <= limit else { throw TemplateLibraryError.fileTooLarge(name, limit) }

        var result = Data()
        result.reserveCapacity(Int(before.st_size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while result.count <= limit {
            let count = min(buffer.count, limit + 1 - result.count)
            let length = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, count) }
            if length == 0 { break }
            if length < 0 {
                let code = errno
                if code == EINTR { continue }
                throw SystemFailure(code)
            }
            result.append(contentsOf: buffer.prefix(length))
        }

        guard result.count <= limit else { throw TemplateLibraryError.fileTooLarge(name, limit) }
        var after = stat()
        var current = stat()
        guard fstat(fd, &after) == 0 else { throw SystemFailure(errno) }
        guard result.count == before.st_size, sameRevision(before, after),
              fstatat(folder, name, &current, AT_SYMLINK_NOFOLLOW) == 0, sameRevision(before, current) else {
            throw TemplateLibraryError.fileChanged(name)
        }
        return result
    }

    static func sameRevision(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_gen == b.st_gen && a.st_size == b.st_size
            && a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec
            && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
    }

    static func publish(_ bytes: Data, as name: String, in folder: Int32) throws {
        let temporary = ".template-\(UUID().uuidString).tmp"
        let fd = openat(folder, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw SystemFailure(errno) }
        var published = false
        defer {
            close(fd)
            if !published { unlinkat(folder, temporary, 0) }
        }
        try bytes.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let count = Darwin.write(fd, buffer.baseAddress?.advanced(by: offset), buffer.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw SystemFailure(count == 0 ? EIO : errno) }
                offset += count
            }
        }
        guard fsync(fd) == 0 else { throw SystemFailure(errno) }
        // Publish a complete record atomically without ever replacing another copy.
        guard renameatx_np(folder, temporary, folder, name, UInt32(RENAME_EXCL)) == 0 else { throw SystemFailure(errno) }
        published = true
    }

    static func report<T>(_ operation: String, _ action: () throws -> T) throws -> T {
        do { return try action() }
        catch let error as TemplateLibraryError { throw error }
        catch { throw TemplateLibraryError.operationFailed(operation, error.localizedDescription) }
    }
}

enum TemplateLibraryError: LocalizedError, Equatable, Sendable {
    case invalidSelection
    case unsupportedFile(String)
    case invalidFilename
    case notRegularFile(String)
    case invalidUTF8(String)
    case fileTooLarge(String, Int)
    case fileChanged(String)
    case invalidDirectory
    case libraryFull(Int)
    case scanLimit
    case operationFailed(String, String)

    var errorDescription: String? {
        switch self {
        case .invalidSelection: return "Choose a local Typst (.typ) file."
        case .unsupportedFile(let name): return "‘\(name)’ is not a Typst (.typ) file."
        case .invalidFilename: return "Choose a .typ file with a valid filename."
        case .notRegularFile(let name): return "‘\(name)’ is not a regular file. Choose a .typ file directly, not a link or folder."
        case .invalidUTF8(let name): return "‘\(name)’ is not valid UTF-8 text."
        case .fileTooLarge(let name, let limit): return "‘\(name)’ exceeds the template size limit of \(limit / 1_024) KiB."
        case .fileChanged(let name): return "‘\(name)’ changed while it was being read. Choose it again."
        case .invalidDirectory: return "The personal template library must be a local folder."
        case .libraryFull(let limit): return "The personal template library is full (\(limit) templates). Remove a template before adding another."
        case .scanLimit: return "The personal template folder has too many entries to load safely."
        case .operationFailed(let operation, let reason): return "Could not \(operation): \(reason)"
        }
    }
}

private struct SystemFailure: LocalizedError {
    let code: Int32
    init(_ code: Int32) { self.code = code }
    var errorDescription: String? { String(cString: strerror(code)) }
}
