import Foundation
import Darwin

public enum ProjectExportError: LocalizedError, Equatable, Sendable {
    case noFiles
    case unsafePath(ProjectPath)
    case pathCollision(ProjectPath)
    case missingDraft(ProjectPath)
    case invalidDestination
    case destinationInProject(URL)
    case destinationExists(URL)
    case destinationChanged(URL)
    case limitExceeded
    case zipFailed(Int32)

    public var errorDescription: String? {
        switch self {
        case .noFiles: return "There are no project files to export."
        case .unsafePath(let path): return "‘\(path)’ cannot be exported because it includes a hidden or build folder or a nonportable ZIP name."
        case .pathCollision(let path): return "‘\(path)’ conflicts with another item in the export."
        case .missingDraft(let path): return "‘\(path)’ has no contents to export."
        case .invalidDestination: return "Choose a new local name in an existing folder for the export."
        case .destinationInProject: return "Choose a destination outside the current project folder."
        case .destinationExists(let url): return "‘\(url.lastPathComponent)’ already exists. Choose a new export name."
        case .destinationChanged: return "The destination folder changed during export. Choose the destination again."
        case .limitExceeded: return "A project export can contain at most 2,000 files and 1 GiB of data."
        case .zipFailed(let status): return "macOS could not create the ZIP archive (ditto status \(status))."
        }
    }
}

/// An explicit, data-only export of project files. Call these synchronous methods off the UI thread.
/// Only `paths` are exported, with matching in-memory text taking precedence over disk contents.
/// Pass the canonical root returned by `ProjectStore`, or nil when all paths have in-memory contents.
public enum ProjectExport {
    /// Writes a new directory with paths relative to the project root; never merges or replaces.
    public static func exportFolder(
        in root: URL?, paths: [ProjectPath], overlays: [ProjectPath: String] = [:], to destination: URL
    ) throws {
        try export(in: root, paths: paths, overlays: overlays, to: destination, zip: false)
    }

    /// Writes a new ZIP with paths relative to the project root, with no enclosing folder.
    public static func exportZIP(
        in root: URL?, paths: [ProjectPath], overlays: [ProjectPath: String] = [:], to destination: URL
    ) throws {
        try export(in: root, paths: paths, overlays: overlays, to: destination, zip: true)
    }

    private static func export(
        in root: URL?, paths: [ProjectPath], overlays: [ProjectPath: String], to destination: URL, zip: Bool
    ) throws {
        guard !paths.isEmpty else { throw ProjectExportError.noFiles }
        guard paths.count <= 2_000 else { throw ProjectExportError.limitExceeded }
        var remaining: Int64 = 1_024 * 1_024 * 1_024
        let paths = try Set(paths).sorted { $0.relativePath.utf8.lexicographicallyPrecedes($1.relativePath.utf8) }.map { path in
            let components = path.exportComponents
            guard components.count <= 64, components.allSatisfy({ component in
                let bytes = component.utf8
                return bytes.first != 46 && !bytes.contains(58) && !bytes.contains(where: { $0 < 32 || $0 == 127 })
                    && bytes.count <= NAME_MAX
            }), !components.dropLast().contains(where: { $0.lowercased() == "build" }) else {
                throw ProjectExportError.unsafePath(path)
            }
            return path
        }
        let name = destination.lastPathComponent
        guard destination.isFileURL, destination.host == nil || destination.host?.lowercased() == "localhost",
              destination.path.utf8.first == 47, !destination.path.utf8.contains(0),
              !name.isEmpty, name != "/", name != ".", name != "..", !name.utf8.contains(47),
              !zip || name.lowercased().hasSuffix(".zip") else { throw ProjectExportError.invalidDestination }

        let source = try root.map { try ExportDirectory(canonical: $0) }
        // The picker may yield a parent alias such as /tmp. Resolve it once, then walk without links.
        let selectedParent = destination.deletingLastPathComponent()
        let parent = try ExportDirectory(canonical: ProjectStore.canonicalRoot(selectedParent.resolvingSymlinksInPath()))
        if let source, try parent.isWithin(source) { throw ProjectExportError.destinationInProject(destination) }
        try parent.requireMissing(name, destination: destination)

        let staging = try ExportStage(in: parent)
        defer { staging.cleanup() }
        for path in paths {
            try staging.add(path) { output in
                if let text = overlays[path] {
                    let count = Int64(text.utf8.count)
                    guard count <= remaining else { throw ProjectExportError.limitExceeded }
                    try Data(text.utf8).withUnsafeBytes { try writeAll($0, to: output.fd, label: path.relativePath) }
                    remaining -= count
                } else if let source {
                    remaining -= try ProjectStore.copyExportBytes(path, from: source, to: output, remaining: remaining)
                } else {
                    throw ProjectExportError.missingDraft(path)
                }
            }
        }
        let itemToPublish = try zip ? staging.makeZIP() : staging.contents
        let nameToPublish = zip ? ExportStage.archiveName : ExportStage.contentsName
        guard let freshParent = try? ExportDirectory(canonical: ProjectStore.canonicalRoot(selectedParent.resolvingSymlinksInPath())),
              (try? freshParent.handle.isSameItem(as: parent.handle)) == true,
              (try? staging.directory.handle.matches(staging.name, in: parent.handle)) == true,
              (try? itemToPublish.handle.matches(nameToPublish, in: staging.directory.handle)) == true else {
            throw ProjectExportError.destinationChanged(destination)
        }
        if let source, try freshParent.isWithin(source) { throw ProjectExportError.destinationInProject(destination) }
        guard renameatx_np(staging.directory.handle.fd, nameToPublish, parent.handle.fd, name, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if code == EEXIST { throw ProjectExportError.destinationExists(destination) }
            throw ProjectStoreError.io(operation: "publish export to", path: destination.path, code: code)
        }
        if zip { staging.hasArchive = false } else { staging.hasContents = false }
    }
}

private extension ProjectPath {
    var exportComponents: [String] {
        relativePath.utf8.split(separator: 47).map { String(decoding: $0, as: UTF8.self) }
    }
}

private extension ProjectStore {
    /// Binary counterpart to `read`, with the same descriptor-relative, no-follow policy. Do not
    /// open the URL returned by `resolve`: a component could change after that check.
    static func copyExportBytes(
        _ path: ProjectPath, from root: ExportDirectory, to output: ExportHandle, remaining: Int64
    ) throws -> Int64 {
        let label = path.relativePath
        func sourceParent() throws -> ExportDirectory {
            try path.exportComponents.dropLast().reduce(root) { parent, name in
                let child = try parent.openDirectory(name)
                guard try child.handle.info().st_flags & UInt32(UF_HIDDEN) == 0 else { throw ProjectExportError.unsafePath(path) }
                return child
            }
        }
        let parent = try sourceParent()
        let initial = try parent.handle.inspect(path.name, label: label)
        guard initial.st_mode & S_IFMT == S_IFREG else { throw ProjectStoreError.notRegularFile(label) }
        guard initial.st_flags & UInt32(UF_HIDDEN) == 0 else { throw ProjectExportError.unsafePath(path) }
        let input = try ExportHandle(openat(parent.handle.fd, path.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC),
                                     operation: "read", label: label)
        let before = try input.info()
        guard before.sameRevision(as: initial) else { throw ProjectStoreError.conflict(path) }
        guard before.st_size >= 0, before.st_size <= remaining else { throw ProjectExportError.limitExceeded }

        var remainingInFile = before.st_size
        var buffer = [UInt8](repeating: 0, count: 128 * 1_024)
        while remainingInFile > 0 {
            let size = min(buffer.count, Int(clamping: remainingInFile))
            let received = buffer.withUnsafeMutableBytes { Darwin.read(input.fd, $0.baseAddress, size) }
            if received < 0 {
                let code = errno
                if code == EINTR { continue }
                throw ProjectStoreError.io(operation: "read", path: label, code: code)
            }
            guard received > 0 else { throw ProjectStoreError.conflict(path) }
            try buffer.withUnsafeBytes { try writeAll(UnsafeRawBufferPointer(rebasing: $0.prefix(received)), to: output.fd, label: label) }
            remainingInFile -= Int64(received)
        }
        let currentParent = try sourceParent()
        guard try currentParent.handle.isSameItem(as: parent.handle),
              try input.info().sameRevision(as: before),
              try currentParent.handle.inspect(path.name, label: label).sameRevision(as: before) else { throw ProjectStoreError.conflict(path) }
        return before.st_size
    }
}

private struct ExportDirectory {
    let handle: ExportHandle
    let label: String

    init(handle: ExportHandle, label: String) {
        self.handle = handle
        self.label = label
    }

    init(canonical url: URL) throws {
        let bytes = url.path.utf8
        guard url.isFileURL, url.host == nil || url.host?.lowercased() == "localhost",
              bytes.first == 47, !bytes.contains(0) else { throw ProjectStoreError.invalidSelection }
        let root = try ExportHandle(open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC), operation: "open", label: "/")
        self = try bytes.split(separator: 47).reduce(ExportDirectory(handle: root, label: "/")) { directory, component in
            let name = String(decoding: component, as: UTF8.self)
            guard name != ".", name != ".." else { throw ProjectStoreError.invalidSelection }
            return try directory.openDirectory(name)
        }
    }

    func openDirectory(_ name: String) throws -> ExportDirectory {
        let label = label == "/" ? "/\(name)" : "\(label)/\(name)"
        let fd = openat(handle.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOTDIR { _ = try handle.inspect(name) }
        let child = try ExportHandle(fd, operation: "open folder", label: label)
        return ExportDirectory(handle: child, label: label)
    }

    func exclusiveFile(_ name: String) throws -> ExportHandle {
        try ExportHandle(openat(handle.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)),
                         operation: "stage", label: name)
    }

    func requireMissing(_ name: String, destination: URL) throws {
        do { _ = try handle.inspect(name); throw ProjectExportError.destinationExists(destination) }
        catch ProjectStoreError.notFound { return }
        catch ProjectStoreError.symlink { throw ProjectExportError.destinationExists(destination) }
    }

    // Compare actual directory identities, including aliases or different spelling on APFS.
    func isWithin(_ root: ExportDirectory) throws -> Bool {
        var directory = self
        for _ in 0..<Int(MAXPATHLEN) {
            if try directory.handle.isSameItem(as: root.handle) { return true }
            let parent = try directory.openDirectory("..")
            if try parent.handle.isSameItem(as: directory.handle) { return false }
            directory = ExportDirectory(handle: parent.handle, label: label)
        }
        throw ProjectExportError.invalidDestination
    }
}

private final class ExportHandle {
    let fd: Int32
    private let label: String

    init(_ fd: Int32, operation: String, label: String) throws {
        if fd < 0 {
            let code = errno
            if code == ENOENT { throw ProjectStoreError.notFound(label) }
            if code == ELOOP { throw ProjectStoreError.symlink(label) }
            if code == ENOTDIR { throw ProjectStoreError.notDirectory(label) }
            throw ProjectStoreError.io(operation: operation, path: label, code: code)
        }
        self.fd = fd
        self.label = label
    }

    deinit { close(fd) }

    func info() throws -> stat {
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw ProjectStoreError.io(operation: "inspect", path: label, code: errno) }
        return info
    }

    func inspect(_ name: String, label: String? = nil) throws -> stat {
        let label = label ?? name
        var info = stat()
        guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT { throw ProjectStoreError.notFound(label) }
            throw ProjectStoreError.io(operation: "inspect", path: label, code: code)
        }
        guard info.st_mode & S_IFMT != S_IFLNK else { throw ProjectStoreError.symlink(label) }
        return info
    }

    func isSameItem(as other: ExportHandle) throws -> Bool { try info().sameItem(as: other.info()) }
    func matches(_ name: String, in parent: ExportHandle) throws -> Bool { try info().sameItem(as: parent.inspect(name)) }
}

private extension stat {
    func sameItem(as other: stat) -> Bool {
        st_dev == other.st_dev && st_ino == other.st_ino && st_gen == other.st_gen
    }

    func sameRevision(as other: stat) -> Bool {
        sameItem(as: other) && st_size == other.st_size && st_mode == other.st_mode && st_flags == other.st_flags
            && st_mtimespec.tv_sec == other.st_mtimespec.tv_sec && st_mtimespec.tv_nsec == other.st_mtimespec.tv_nsec
            && st_ctimespec.tv_sec == other.st_ctimespec.tv_sec && st_ctimespec.tv_nsec == other.st_ctimespec.tv_nsec
    }
}

private func writeAll(_ bytes: UnsafeRawBufferPointer, to fd: Int32, label: String) throws {
    var offset = 0
    while offset < bytes.count {
        let written = Darwin.write(fd, bytes.baseAddress?.advanced(by: offset), bytes.count - offset)
        if written < 0, errno == EINTR { continue }
        guard written > 0 else { throw ProjectStoreError.io(operation: "write export data to", path: label, code: written == 0 ? EIO : errno) }
        offset += written
    }
}

private final class ExportStage {
    static let contentsName = "contents"
    static let archiveName = "project.zip"
    let name: String
    let directory: ExportDirectory
    let contents: ExportDirectory
    let parent: ExportDirectory
    var hasContents = true
    var hasArchive = false

    // Remember only what we create, so failure cleanup does not enumerate another folder or follow links.
    private var files: [ProjectPath] = []
    private var folders: [ProjectPath] = []
    private var knownFolders: Set<ProjectPath> = []

    init(in parent: ExportDirectory) throws {
        self.parent = parent
        name = ".quillframe-export-\(UUID().uuidString)"
        guard mkdirat(parent.handle.fd, name, mode_t(0o700)) == 0 else {
            throw ProjectStoreError.io(operation: "stage export in", path: parent.label, code: errno)
        }
        do { directory = try parent.openDirectory(name) }
        catch { unlinkat(parent.handle.fd, name, AT_REMOVEDIR); throw error }
        do {
            guard mkdirat(directory.handle.fd, Self.contentsName, mode_t(0o700)) == 0 else {
                throw ProjectStoreError.io(operation: "stage export in", path: parent.label, code: errno)
            }
            contents = try directory.openDirectory(Self.contentsName)
        } catch {
            unlinkat(directory.handle.fd, Self.contentsName, AT_REMOVEDIR)
            unlinkat(parent.handle.fd, name, AT_REMOVEDIR)
            throw error
        }
    }

    func add(_ path: ProjectPath, write: (ExportHandle) throws -> Void) throws {
        var folder = contents
        var prefix: [String] = []
        for name in path.exportComponents.dropLast() {
            prefix.append(name)
            let key = try ProjectPath(prefix.joined(separator: "/"))
            if knownFolders.contains(key) { folder = try folder.openDirectory(name); continue }
            guard mkdirat(folder.handle.fd, name, mode_t(0o700)) == 0 else {
                let code = errno
                if code == EEXIST { throw ProjectExportError.pathCollision(path) }
                throw ProjectStoreError.io(operation: "stage folder for", path: path.relativePath, code: code)
            }
            knownFolders.insert(key)
            folders.append(key)
            folder = try folder.openDirectory(name)
        }
        let output: ExportHandle
        do { output = try folder.exclusiveFile(path.name) }
        catch ProjectStoreError.io(_, _, EEXIST) { throw ProjectExportError.pathCollision(path) }
        files.append(path)
        try write(output)
        guard fsync(output.fd) == 0 else { throw ProjectStoreError.io(operation: "sync", path: path.relativePath, code: errno) }
    }

    func makeZIP() throws -> ExportDirectory {
        let output = try directory.exclusiveFile(Self.archiveName)
        hasArchive = true
        try runDitto(in: contents.handle, writingTo: output)
        guard try output.info().st_size > 0 else { throw ProjectExportError.zipFailed(0) }
        guard fsync(output.fd) == 0 else { throw ProjectStoreError.io(operation: "sync", path: Self.archiveName, code: errno) }
        return ExportDirectory(handle: output, label: Self.archiveName)
    }

    func cleanup() {
        if hasArchive { unlinkat(directory.handle.fd, Self.archiveName, 0) }
        if hasContents {
            func remove(_ path: ProjectPath, flags: Int32) {
                let components = path.exportComponents
                guard let folder = try? components.dropLast().reduce(contents, { try $0.openDirectory($1) }) else { return }
                unlinkat(folder.handle.fd, path.name, flags)
            }
            for file in files { remove(file, flags: 0) }
            for folder in folders.reversed() { remove(folder, flags: AT_REMOVEDIR) }
            if (try? contents.handle.matches(Self.contentsName, in: directory.handle)) == true {
                unlinkat(directory.handle.fd, Self.contentsName, AT_REMOVEDIR)
            }
        }
        if (try? directory.handle.matches(name, in: parent.handle)) == true { unlinkat(parent.handle.fd, name, AT_REMOVEDIR) }
    }
}

private func runDitto(in directory: ExportHandle, writingTo output: ExportHandle) throws {
    var actions: posix_spawn_file_actions_t?
    func check(_ code: Int32) throws {
        guard code == 0 else { throw ProjectStoreError.io(operation: "run ditto for", path: "ZIP archive", code: code) }
    }
    try check(posix_spawn_file_actions_init(&actions))
    defer { posix_spawn_file_actions_destroy(&actions) }
    // Pin the child working directory to staging, and let ditto write its ZIP to the staged fd.
    #if compiler(>=6.2)
    if #available(macOS 26, *) {
        try check(posix_spawn_file_actions_addfchdir(&actions, directory.fd))
    } else {
        try check(posix_spawn_file_actions_addfchdir_np(&actions, directory.fd))
    }
    #else
    try check(posix_spawn_file_actions_addfchdir_np(&actions, directory.fd))
    #endif
    try check(posix_spawn_file_actions_adddup2(&actions, output.fd, STDOUT_FILENO))
    // No shell, no inherited DITTO_* options, and no pipes that can fill while waiting for the child.
    let arguments = ["/usr/bin/ditto", "-c", "-k", "--norsrc", "--noextattr", "--noacl", "--noqtn", ".", "-"]
    var argv = arguments.map { strdup($0) }
    defer { argv.forEach { free($0) } }
    guard argv.allSatisfy({ $0 != nil }) else { try check(ENOMEM); return }
    argv.append(nil)
    var environment: [UnsafeMutablePointer<CChar>?] = [nil]
    var pid: pid_t = 0
    try check(posix_spawn(&pid, "/usr/bin/ditto", &actions, nil, &argv, &environment))
    var status: Int32 = 0
    while waitpid(pid, &status, 0) < 0 {
        let code = errno
        if code != EINTR { try check(code) }
    }
    guard status == 0 else {
        let signal = status & 0x7f
        throw ProjectExportError.zipFailed(signal == 0 ? (status >> 8) & 0xff : 128 + signal)
    }
}
