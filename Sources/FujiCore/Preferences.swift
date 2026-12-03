import Foundation

public enum FolderStructure: String, CaseIterable, Codable, Identifiable, Sendable {
    case single = "Single directory", year = "Year", month = "Year/Month", day = "Year/Month/Day"
    case model = "Camera model/Year/Month/Day", custom = "Custom date pattern"
    public var id: Self { self }
}

public struct FilterPreset: Codable, Identifiable, Sendable {
    public var id = UUID()
    public var name: String
    public var filters: Filters

    public init(name: String, filters: Filters) {
        self.name = name
        self.filters = filters
    }
}

public struct Preferences: Codable, Sendable {
    public var filters = Filters()
    public var presets: [FilterPreset] = []
    public var defaultPreset: UUID?
    public var cameras: [Camera] = []
    public var mode: ConnectionMode = .wifi
    public var address = ""
    public var automatic = false
    public var notifications = true
    public var destination = Self.defaultDestination
    public static var defaultDestination: String {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Fujifilm", isDirectory: true).path
    }
    public var folderStructure: FolderStructure = .day
    public var folderPattern = "yyyy/MM/dd"
    public var timezoneIdentifier = ""
    public var retryLimit = 2
    public var clientName = "FujiSync-" + UUID().uuidString.prefix(6)

    public init() {}

    public var cameraTimezone: TimeZone { TimeZone(identifier: timezoneIdentifier) ?? .current }

    public static func load(from store: UserDefaults, key: String = "preferences") -> Preferences {
        guard let data = store.data(forKey: key) else { return Preferences() }
        return (try? JSONDecoder().decode(Preferences.self, from: data)) ?? Preferences()
    }

    public func save(to store: UserDefaults, key: String = "preferences") throws {
        store.set(try JSONEncoder().encode(self), forKey: key)
    }
}
