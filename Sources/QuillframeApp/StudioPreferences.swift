import Foundation
import QuillframeEditor
import SwiftUI

struct RecentWorkspace: Codable, Identifiable, Equatable {
    let url: URL
    let title: String
    let lastOpened: Date
    var id: URL { url }
}

struct StudioSettings: Codable, Equatable {
    var liveTypesetting = true
    var wrapsLines = true
    var fontSize: Double = 12
    var allowPackageDownloads = false
    var input = EditorInputSettings()

    static let eraserRange: ClosedRange<CGFloat> = 3...48
    static func clampedRadius(_ value: CGFloat) -> CGFloat {
        min(eraserRange.upperBound, max(eraserRange.lowerBound, value.rounded()))
    }

    var eraserRadius: CGFloat = 14
    var autoSaveEnabled = true
    var autoSaveIntervalMinutes = 2 {
        didSet { autoSaveIntervalMinutes = Self.clampMinutes(autoSaveIntervalMinutes) }
    }

    static let autoSaveRange = 1...60

    private static func clampMinutes(_ minutes: Int) -> Int {
        min(autoSaveRange.upperBound, max(autoSaveRange.lowerBound, minutes))
    }

    init() {}

    // Keep v1 preferences (in particular the network opt-in) when adding new keys.
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        liveTypesetting = try values.decodeIfPresent(Bool.self, forKey: .liveTypesetting) ?? liveTypesetting
        wrapsLines = try values.decodeIfPresent(Bool.self, forKey: .wrapsLines) ?? wrapsLines
        fontSize = try values.decodeIfPresent(Double.self, forKey: .fontSize) ?? fontSize
        allowPackageDownloads = try values.decodeIfPresent(Bool.self, forKey: .allowPackageDownloads) ?? allowPackageDownloads
        // An unrecognized input format must not discard the rest of the preferences.
        input = (try? values.decode(EditorInputSettings.self, forKey: .input)) ?? input
        eraserRadius = Self.clampedRadius(try values.decodeIfPresent(CGFloat.self, forKey: .eraserRadius) ?? eraserRadius)
        autoSaveEnabled = try values.decodeIfPresent(Bool.self, forKey: .autoSaveEnabled) ?? autoSaveEnabled
        autoSaveIntervalMinutes = Self.clampMinutes(try values.decodeIfPresent(Int.self, forKey: .autoSaveIntervalMinutes) ?? autoSaveIntervalMinutes)
    }
}

@MainActor
final class StudioPreferences: ObservableObject {
    @Published var settings: StudioSettings {
        didSet { save(settings, key: "studio.preferences.v1") }
    }
    @Published private(set) var recent: [RecentWorkspace] {
        didSet { save(recent, key: "studio.recents.v1") }
    }

    private let defaults: UserDefaults?
    var remembersSystemRecents: Bool { defaults != nil }

    init(defaults: UserDefaults? = .standard) {
        self.defaults = defaults
        var settings = Self.load(StudioSettings.self, key: "studio.preferences.v1", from: defaults) ?? StudioSettings()
        settings.fontSize = min(24, max(9, settings.fontSize))
        self.settings = settings
        self.recent = Self.load([RecentWorkspace].self, key: "studio.recents.v1", from: defaults) ?? []
    }

    func remember(_ url: URL, title: String) {
        var updated = recent.filter { $0.url != url }
        updated.insert(RecentWorkspace(url: url, title: title, lastOpened: .now), at: 0)
        recent = Array(updated.prefix(12))
    }

    func forget(_ url: URL) {
        recent = recent.filter { $0.url != url }
    }

    private static func load<Value: Decodable>(_ type: Value.Type, key: String, from defaults: UserDefaults?) -> Value? {
        guard let data = defaults?.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func save<Value: Encodable>(_ value: Value, key: String) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        defaults?.set(data, forKey: key)
    }
}
