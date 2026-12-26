import Foundation
import QuillframeWorkspace
import SwiftUI

/// The welcome window's view of the on-disk template library. Keep I/O off the main actor
/// and serialize changes so the list is only updated after a successful write.
@MainActor
final class TemplateCatalog: ObservableObject {
    enum Status: Equatable {
        case unloaded, busy, ready, failed(String)
    }

    @Published private(set) var status: Status = .unloaded
    private(set) var entries: [SavedTemplate] = [] {
        didSet { templates = DocumentTemplate.welcomeTemplates + DocumentTemplate.customTemplates(entries) }
    }
    @Published private(set) var templates = DocumentTemplate.welcomeTemplates
    private let library: TemplateLibrary?

    static var standardDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Quillframe", isDirectory: true)
            .appendingPathComponent("Templates", isDirectory: true)
    }

    var canManage: Bool { status == .ready }

    init(directory: URL?) {
        self.library = directory.map(TemplateLibrary.init(directory:))
    }

    func loadIfNeeded() async {
        if status == .ready || status == .busy { return }
        guard let library else { return }
        status = .busy
        do {
            let saved = try await Task.detached(priority: .utility) { try library.list() }.value
            entries = saved.sorted(by: Self.displayOrder)
            status = .ready
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func add(from url: URL) async throws -> UUID {
        let library = try beginChange()
        defer { status = .ready }
        let template = try await Task.detached(priority: .userInitiated) { try library.add(from: url) }.value
        entries = (entries + [template]).sorted(by: Self.displayOrder)
        return template.id
    }

    func remove(_ id: UUID) async throws {
        let library = try beginChange()
        defer { status = .ready }
        try await Task.detached(priority: .userInitiated) { try library.remove(id) }.value
        entries.removeAll { $0.id == id }
    }

    private static func displayOrder(_ lhs: SavedTemplate, _ rhs: SavedTemplate) -> Bool {
        let order = lhs.filename.localizedStandardCompare(rhs.filename)
        return order == .orderedSame ? lhs.id.uuidString < rhs.id.uuidString : order == .orderedAscending
    }

    private func beginChange() throws -> TemplateLibrary {
        guard canManage, let library else { throw LibraryNotReady() }
        status = .busy
        return library
    }

    private struct LibraryNotReady: LocalizedError {
        var errorDescription: String? { "The personal template library isn’t ready. Try again in a moment." }
    }
}
