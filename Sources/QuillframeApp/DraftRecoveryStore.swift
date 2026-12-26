import Foundation
import QuillframeWorkspace

struct DraftRecoveryRecord: Codable, Identifiable, Equatable, Sendable {
    let id: UUID
    let generation: UInt64
    let sourceName: String
    let sourceLocation: String?
    let text: String
    let updatedAt: Date

    var byteCount: Int { text.utf8.count }
}

/// Crash-recovery journals are deliberately separate from project sources.
/// A journal is only removed after an explicit successful save or dismissal.
actor DraftRecoveryStore {
    static var standardDirectory: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Quillframe", isDirectory: true)
            .appendingPathComponent("Recovery", isDirectory: true)
    }

    private let directory: URL
    private var discardedThrough: [UUID: UInt64] = [:]
    private var newestWritten: [UUID: UInt64] = [:]

    init(directory: URL) { self.directory = directory }

    func records() throws -> [DraftRecoveryRecord] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let urls = try FileManager.default.contentsOfDirectory(at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])
        let latest = urls.compactMap { url -> (URL, Date)? in
            guard url.pathExtension == "qfrecovery",
                  let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate else { return nil }
            return (url, date)
        }.sorted { $0.1 > $1.1 }
        // Bound the welcome menu, but do not delete unsaved work to enforce that limit.
        return Array(latest.lazy.compactMap { self.read($0.0) }.prefix(Self.maxRecords))
    }

    func write(_ record: DraftRecoveryRecord) throws {
        guard record.byteCount <= Self.maxRecordBytes else { throw RecoveryStoreError.tooLarge }
        if let cutoff = discardedThrough[record.id], record.generation <= cutoff { return }
        let url = fileURL(for: record.id)
        if let current = read(url), current.generation > record.generation { return }
        if let newest = newestWritten[record.id], newest > record.generation { return }
        try ensureDirectory()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        newestWritten[record.id] = record.generation
    }

    func discard(_ id: UUID, through generation: UInt64) throws {
        discardedThrough[id] = max(discardedThrough[id] ?? 0, generation)
        let url = fileURL(for: id)
        guard let current = read(url), current.generation <= generation else { return }
        try FileManager.default.removeItem(at: url)
        newestWritten[id] = nil
    }

    func dismiss(_ record: DraftRecoveryRecord) throws {
        try discard(record.id, through: record.generation)
    }

    private static let maxRecordBytes = 16 * 1_024 * 1_024
    private static let maxRecords = 64

    private func fileURL(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString).appendingPathExtension("qfrecovery")
    }

    private func read(_ url: URL) -> DraftRecoveryRecord? {
        // JSON escapes can expand a valid source well past its original byte count.
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size <= Self.maxRecordBytes * 6 + 65536,
              let data = try? Data(contentsOf: url),
              let record = try? JSONDecoder().decode(DraftRecoveryRecord.self, from: data),
              fileURL(for: record.id).lastPathComponent == url.lastPathComponent,
              record.byteCount <= Self.maxRecordBytes else { return nil }
        return record
    }

    private func ensureDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    private enum RecoveryStoreError: LocalizedError {
        case tooLarge
        var errorDescription: String? { "This draft is larger than the recovery snapshot limit." }
    }
}
