import CryptoKit
import Darwin
import Foundation

/// Downloads the original CUC Slides project only when the user chooses to create one.
public enum CUCSlideProject {
    public static let upstream = URL(string: "https://github.com/FSMargoo/cuc-slider-template-typst")!
    static let revision = "0de38078320309bc8e848409cc91d315877c0566"
    private static let rawRoot = URL(string: "https://raw.githubusercontent.com/FSMargoo/cuc-slider-template-typst/\(revision)/")!

    enum Member: String, CaseIterable, Sendable {
        case entry = "main.typ"
        case template = "cuc-slides.typ"
        case cover = "assets/cuc-facade-cover.png"
        case logo = "assets/cuc-logo-white-solid.png"

        var url: URL { rawRoot.appendingPathComponent(rawValue) }
        var name: String { String(rawValue.split(separator: "/").last!) }
        var isAsset: Bool { self == .cover || self == .logo }
    }

    struct Part: Sendable {
        let member: Member
        let count: Int
        let sha256: String

        func verify(_ data: Data) throws {
            guard data.count == count else { throw Failure.unexpectedSize(member) }
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard digest == sha256 else { throw Failure.unexpectedContents(member) }
        }
    }

    // Only these four regular files from the pinned tree are fetched; no archive is extracted.
    static let snapshot = [
        Part(member: .entry, count: 842, sha256: "747d0c241a0257becf3b86f1e6ee1b68ecee2ade0821a70ae576bea9465a4cf5"),
        Part(member: .template, count: 7_725, sha256: "7f1f3fbd450040c73af6476aedc4e37d0e814064a8adcb5c67a985d171f779be"),
        Part(member: .cover, count: 1_010_072, sha256: "209651e3f75dc6a59b4a837f525e399b84a7544f60ca23e028fbc39af54791df"),
        Part(member: .logo, count: 84_664, sha256: "7315a679de1db54696b5ff6b1c1fbecc2f934b843a43d82a8ed2e3372f10a6ba"),
    ]

    enum Failure: LocalizedError, Equatable, Sendable {
        case unexpectedResponse(Member, Int?)
        case unexpectedSize(Member)
        case unexpectedContents(Member)
        case incompleteSnapshot
        case projectNamesInUse

        var errorDescription: String? {
            switch self {
            case .unexpectedResponse(let member, let status):
                let code = status.map { " (HTTP \($0))" } ?? ""
                return "GitHub did not return ‘\(member.name)’ for the CUC Slides project\(code)."
            case .unexpectedSize(let member):
                return "The size of ‘\(member.name)’ does not match the CUC Slides release."
            case .unexpectedContents(let member):
                return "The contents of ‘\(member.name)’ do not match the CUC Slides release."
            case .incompleteSnapshot: return "The CUC Slides project is missing required files."
            case .projectNamesInUse: return "Choose another folder for the new CUC Slides project."
            }
        }
    }

    /// Creates a uniquely named project in an existing local folder; never replaces an item.
    public static func install(in parent: URL) async throws -> URL {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 30
        let session = URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        return try await install(in: parent) { part in try await download(part, using: session) }
    }

    static func install(
        in parent: URL, manifest: [Part] = snapshot, fetch: (Part) async throws -> Data
    ) async throws -> URL {
        let destination = try Destination(parent)
        var files: [Member: Data] = [:]
        for part in manifest {
            try Task.checkCancellation()
            let data = try await fetch(part)
            try part.verify(data)
            files[part.member] = data
        }
        return try stage(files, in: destination)
    }

    /// Materializes a complete local snapshot, without network access or remote paths.
    static func stage(_ files: [Member: Data], in parent: URL) throws -> URL {
        try stage(files, in: Destination(parent))
    }

    private static func download(_ part: Part, using session: URLSession) async throws -> Data {
        var request = URLRequest(url: part.member.url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200, http.url == request.url else {
            throw Failure.unexpectedResponse(part.member, (response as? HTTPURLResponse)?.statusCode)
        }
        guard response.expectedContentLength < 0 || response.expectedContentLength == Int64(part.count) else {
            throw Failure.unexpectedSize(part.member)
        }
        var data = Data()
        data.reserveCapacity(part.count)
        for try await byte in bytes {
            // The decoded body must stay bounded even if the server omits or lies about its length.
            guard data.count < part.count else { throw Failure.unexpectedSize(part.member) }
            data.append(byte)
        }
        return data
    }

    private static func stage(_ files: [Member: Data], in destination: Destination) throws -> URL {
        guard files.count == Member.allCases.count else { throw Failure.incompleteSnapshot }
        try Task.checkCancellation()
        try destination.verify()
        let parent = destination.handle
        let temporaryName = ".quillframe-cuc-slides-\(UUID().uuidString)"
        let temporary = try DirectoryEntry.createDirectory(temporaryName, in: parent)
        var staged = [temporary]
        var published = false
        defer {
            if !published {
                // Remove only the exact directory entries created by this operation.
                for item in staged.reversed() { item.removeIfUnchanged() }
            }
        }
        let assets = try DirectoryEntry.createDirectory("assets", in: temporary.handle)
        staged.append(assets)
        func write(_ data: Data, as name: String, in directory: Handle) throws {
            let file = try DirectoryEntry.createFile(name, in: directory)
            staged.append(file)
            let writer = FileHandle(fileDescriptor: file.handle.fd, closeOnDealloc: false)
            try writer.write(contentsOf: data)
            try writer.synchronize()
        }
        for member in Member.allCases {
            guard let data = files[member] else { throw Failure.incompleteSnapshot }
            try write(data, as: member.name, in: member.isAsset ? assets.handle : temporary.handle)
        }
        let attribution = """
            # CUC Slides

            This project was downloaded from the [CUC Slides repository](\(upstream.absoluteString))
            at [commit `\(revision)`](\(upstream.absoluteString)/tree/\(revision)).
            The Typst sources and image assets are unchanged from that snapshot.

            """
        try write(Data(attribution.utf8), as: "README.md", in: temporary.handle)
        try Task.checkCancellation()
        try destination.verify()
        guard staged.allSatisfy(\.stillNamed) else {
            throw ProjectStoreError.changedSelection(destination.url)
        }
        for serial in 1...1_000 {
            let name = serial == 1 ? "CUC Slides" : "CUC Slides \(serial)"
            if renameatx_np(parent.fd, temporaryName, parent.fd, name, UInt32(RENAME_EXCL)) == 0 {
                published = true
                return destination.url.appendingPathComponent(name, isDirectory: true)
            }
            let code = errno
            guard code == EEXIST else { throw ProjectStoreError.io(operation: "publish", path: name, code: code) }
        }
        throw Failure.projectNamesInUse
    }
}

private final class NoRedirects: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

private struct Destination {
    let url: URL
    let handle: Handle

    init(_ selection: URL) throws {
        url = try ProjectStore.canonicalRoot(selection)
        handle = try Handle(Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), path: url.path)
        try verify()
    }

    func verify() throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, handle.matches(info) else {
            throw ProjectStoreError.changedSelection(url)
        }
    }
}

private final class Handle {
    let fd: Int32
    private let identity: stat

    init(_ fd: Int32, path: String) throws {
        guard fd >= 0 else { throw ProjectStoreError.io(operation: "open", path: path, code: errno) }
        var info = stat()
        guard fstat(fd, &info) == 0 else {
            let code = errno
            close(fd)
            throw ProjectStoreError.io(operation: "inspect", path: path, code: code)
        }
        self.fd = fd
        identity = info
    }

    deinit { close(fd) }

    func matches(_ info: stat) -> Bool { identity.st_dev == info.st_dev && identity.st_ino == info.st_ino }
}

private struct DirectoryEntry {
    let parent: Handle
    let handle: Handle
    let name: String
    let isDirectory: Bool

    var stillNamed: Bool {
        var info = stat()
        return fstatat(parent.fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 && handle.matches(info)
    }

    static func createDirectory(_ name: String, in parent: Handle) throws -> Self {
        guard mkdirat(parent.fd, name, 0o700) == 0 else {
            throw ProjectStoreError.io(operation: "create folder", path: name, code: errno)
        }
        let handle = try Handle(openat(parent.fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC), path: name)
        return Self(parent: parent, handle: handle, name: name, isDirectory: true)
    }

    static func createFile(_ name: String, in parent: Handle) throws -> Self {
        let handle = try Handle(openat(parent.fd, name, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644), path: name)
        return Self(parent: parent, handle: handle, name: name, isDirectory: false)
    }

    func removeIfUnchanged() {
        if stillNamed { unlinkat(parent.fd, name, isDirectory ? AT_REMOVEDIR : 0) }
    }
}
