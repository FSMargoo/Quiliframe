import Darwin
import Foundation

public struct CompileRequest: Encodable, Sendable {
    public let root: String?
    public let entry: String
    public let overlays: [String: String]
    public let allowNetwork: Bool

    public init(root: String?, entry: String, overlays: [String: String], allowNetwork: Bool = false) {
        self.root = root
        self.entry = entry
        self.overlays = overlays
        self.allowNetwork = allowNetwork
    }

    // A missing root means an isolated draft, not the process working directory.
    private enum CodingKeys: CodingKey { case root, entry, overlays, allowNetwork }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(root, forKey: .root)
        try values.encode(entry, forKey: .entry)
        try values.encode(overlays, forKey: .overlays)
        try values.encode(allowNetwork, forKey: .allowNetwork)
    }
}

public struct CompilerDiagnostic: Decodable, Sendable, Equatable, Identifiable {
    public enum Severity: String, Decodable, Sendable { case error, warning }

    public let severity: Severity
    public let message: String
    public let hints: [String]
    public let path: String?
    public let line: Int?
    public let column: Int?

    public var id: String {
        [severity.rawValue, path ?? "", line.map(String.init) ?? "", column.map(String.init) ?? "", message].joined(separator: "\u{1F}")
    }
}

public struct CompileResult: Sendable {
    public let ticket: UUID
    public let pdf: Data?
    public let pageCount: Int
    public let elapsedMs: Double
    public let diagnostics: [CompilerDiagnostic]
}

public struct PreviewLocation: Decodable, Sendable {
    public let page: UInt32
    public let x: Double
    public let y: Double

    public init(page: UInt32, x: Double, y: Double) {
        self.page = page
        self.x = x
        self.y = y
    }
}

public struct SourceLocation: Decodable, Sendable {
    public let path: String
    public let line: Int
    public let column: Int
}

public enum CompilerServiceError: LocalizedError, Equatable {
    case missingLibrary
    case load(String)
    case missingSymbol(String)
    case initialization
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .missingLibrary: "The embedded Typst engine is missing. Run Quillframe from the complete app bundle."
        case let .load(message): "The embedded Typst engine could not be loaded. \(message)"
        case let .missingSymbol(name): "The app and its bundled Typst engine are incompatible (missing \(name))."
        case .initialization: "The embedded Typst engine could not be initialized."
        case .invalidResponse: "The embedded Typst engine returned an invalid response."
        }
    }
}

/// Typesetting/navigation and completion each own a queue and a native World.
/// Completion snapshots never replace the successful preview's source snapshot.
public final class CompilerService: @unchecked Sendable {
    public static var bundledLibrary: URL? {
        Bundle.main.privateFrameworksURL?.appendingPathComponent("libquillframe_typst.dylib")
    }

    private let queue = DispatchQueue(label: "app.quillframe.typesetter", qos: .userInitiated)
    private let libraryURL: URL?
    private var engine: NativeEngine?
    private var lastSuccessfulTicket: UUID?
    private let completion = LatestCompletionQueue()
    private var completionEngine: NativeEngine? // Accessed only by the completion queue.

    public init(libraryURL: URL? = CompilerService.bundledLibrary) {
        self.libraryURL = libraryURL
    }

    /// Queue font discovery without a source request or a preview ticket.
    /// Real work on the same queue reuses the handle and still reports errors.
    public func prewarm() {
        queue.async(qos: .utility) { [weak self] in _ = try? self?.loadEngine() }
    }

    public func prepare() async throws -> String {
        try await perform { try $0.loadEngine().version() }
    }

    public func compile(_ request: CompileRequest, ticket: UUID = UUID()) async throws -> CompileResult {
        try await perform { service in
            service.lastSuccessfulTicket = nil
            let result = try service.loadEngine().compile(request, ticket: ticket)
            if result.pdf != nil { service.lastSuccessfulTicket = ticket }
            return result
        }
    }

    public func reveal(path: String, line: Int, column: Int, for ticket: UUID) async throws -> PreviewLocation? {
        guard let row = UInt32(exactly: line), let col = UInt32(exactly: column), row > 0, col > 0 else { return nil }
        return try await perform { service in
            guard service.lastSuccessfulTicket == ticket else { return nil }
            return try service.engine?.reveal(path: path, line: row, column: col)
        }
    }

    public func source(at location: PreviewLocation, for ticket: UUID) async throws -> SourceLocation? {
        try await perform { service in
            guard service.lastSuccessfulTicket == ticket else { return nil }
            return try service.engine?.source(at: location)
        }
    }

    /// Only the latest query for this service is kept. Superseded or cancelled
    /// callers get CancellationError, even if Typst is already computing their query.
    public func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        try await completion.submit {
            try self.loadCompletionEngine().complete(request)
        }
    }

    private func loadEngine() throws -> NativeEngine {
        if let engine { return engine }
        let engine = try makeEngine()
        self.engine = engine
        return engine
    }

    private func loadCompletionEngine() throws -> NativeEngine {
        if let completionEngine { return completionEngine }
        let engine = try makeEngine()
        completionEngine = engine
        return engine
    }

    private func makeEngine() throws -> NativeEngine {
        guard let libraryURL, FileManager.default.fileExists(atPath: libraryURL.path) else {
            throw CompilerServiceError.missingLibrary
        }
        return try NativeEngine(libraryURL: libraryURL)
    }

    private func perform<Value: Sendable>(_ operation: @escaping @Sendable (CompilerService) throws -> Value) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try operation(self) })
            }
        }
    }
}

private final class NativeEngine {
    private typealias Create = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias Free = @convention(c) (UnsafeMutableRawPointer) -> Void
    private typealias Version = @convention(c) () -> UnsafePointer<CChar>?
    private typealias Query = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
    private typealias ResultJSON = @convention(c) (UnsafeMutableRawPointer) -> UnsafePointer<CChar>?
    private typealias ResultPDF = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<Int>) -> UnsafePointer<UInt8>?
    private typealias JumpSource = @convention(c) (UnsafeMutableRawPointer, UnsafePointer<CChar>, UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias JumpPreview = @convention(c) (UnsafeMutableRawPointer, UInt32, Double, Double) -> UnsafeMutableRawPointer?

    private struct Metadata: Decodable {
        let diagnostics: [CompilerDiagnostic]
        let pageCount: Int
        let elapsedMs: Double
    }

    private let library: UnsafeMutableRawPointer
    private let engine: UnsafeMutableRawPointer
    private let freeEngine: Free
    private let readVersion: Version
    private let compileSource: Query
    private let completeSource: Query?
    private let readJSON: ResultJSON
    private let readPDF: ResultPDF
    private let freeResult: Free
    private let jumpSource: JumpSource?
    private let jumpPreview: JumpPreview?
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(libraryURL: URL) throws {
        guard let library = dlopen(libraryURL.path, RTLD_NOW | RTLD_LOCAL) else {
            throw CompilerServiceError.load(dlerror().map { String(cString: $0) } ?? "Unknown loader error")
        }
        var opened = false
        defer { if !opened { dlclose(library) } }
        func load<T>(_ symbol: String, _: T.Type) throws -> T {
            guard let address = dlsym(library, symbol) else { throw CompilerServiceError.missingSymbol(symbol) }
            return unsafeBitCast(address, to: T.self)
        }

        self.library = library
        freeEngine = try load("qf_engine_free", Free.self)
        readVersion = try load("qf_engine_version", Version.self)
        compileSource = try load("qf_engine_compile", Query.self)
        completeSource = try? load("qf_engine_complete", Query.self)
        readJSON = try load("qf_result_json", ResultJSON.self)
        readPDF = try load("qf_result_pdf", ResultPDF.self)
        freeResult = try load("qf_result_free", Free.self)
        jumpSource = try? load("qf_engine_jump_from_source", JumpSource.self)
        jumpPreview = try? load("qf_engine_jump_from_preview", JumpPreview.self)
        let create = try load("qf_engine_new", Create.self)
        guard let engine = create() else { throw CompilerServiceError.initialization }
        self.engine = engine
        opened = true
    }

    deinit {
        freeEngine(engine)
        dlclose(library)
    }

    func version() throws -> String {
        guard let value = readVersion(), let version = String(validatingUTF8: value) else {
            throw CompilerServiceError.invalidResponse
        }
        return version
    }

    func compile(_ request: CompileRequest, ticket: UUID) throws -> CompileResult {
        let json = String(decoding: try encoder.encode(request), as: UTF8.self)
        guard let pointer = json.withCString({ compileSource(engine, $0) }) else {
            throw CompilerServiceError.invalidResponse
        }
        defer { freeResult(pointer) }
        let metadata = try decoder.decode(Metadata.self, from: jsonData(pointer))
        var length = 0
        let bytes = readPDF(pointer, &length)
        guard (metadata.pageCount > 0) == (bytes != nil && length > 0), length >= 0 else {
            throw CompilerServiceError.invalidResponse
        }
        return CompileResult(ticket: ticket, pdf: bytes.map { Data(bytes: $0, count: length) },
                             pageCount: metadata.pageCount, elapsedMs: metadata.elapsedMs, diagnostics: metadata.diagnostics)
    }

    func complete(_ request: CompletionRequest) throws -> CompletionResponse {
        guard let completeSource else { throw CompilerServiceError.missingSymbol("qf_engine_complete") }
        let json = String(decoding: try encoder.encode(request), as: UTF8.self)
        guard let pointer = json.withCString({ completeSource(engine, $0) }) else {
            throw CompilerServiceError.invalidResponse
        }
        defer { freeResult(pointer) }
        let response = try decoder.decode(CompletionResponse.self, from: jsonData(pointer))
        guard response.replaceStartByte >= 0, response.replaceEndByte >= response.replaceStartByte else {
            throw CompilerServiceError.invalidResponse
        }
        return response
    }

    func reveal(path: String, line: UInt32, column: UInt32) throws -> PreviewLocation? {
        guard let pointer = path.withCString({ jumpSource?(engine, $0, line, column) }) else { return nil }
        defer { freeResult(pointer) }
        return try decoder.decode(PreviewLocation?.self, from: jsonData(pointer))
    }

    func source(at location: PreviewLocation) throws -> SourceLocation? {
        guard let pointer = jumpPreview?(engine, location.page, location.x, location.y) else { return nil }
        defer { freeResult(pointer) }
        return try decoder.decode(SourceLocation?.self, from: jsonData(pointer))
    }

    private func jsonData(_ pointer: UnsafeMutableRawPointer) throws -> Data {
        guard let bytes = readJSON(pointer) else { throw CompilerServiceError.invalidResponse }
        return Data(bytes: bytes, count: strlen(bytes))
    }
}
