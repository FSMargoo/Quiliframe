import Foundation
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
