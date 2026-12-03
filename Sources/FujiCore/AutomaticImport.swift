import Foundation

public struct AutomaticImport: Sendable {
    private var attempted = Set<String>()

    public init() {}

    public mutating func shouldStart(enabled: Bool, registered: Bool, camera: Camera,
                                     preview: ImportPreview, date: Date = Date(), calendar: Calendar = .current) -> Bool {
        guard enabled, registered, !preview.files.isEmpty else { return false }
        let day = calendar.startOfDay(for: date).timeIntervalSince1970
        let files = (preview.files + preview.duplicates).map { $0.fingerprint ?? $0.retryKey ?? "\($0.filename):\($0.bytes ?? -1)" }.sorted()
        let key = ([camera.id, String(day)] + files).map { "\($0.utf8.count):\($0)" }.joined()
        return attempted.insert(key).inserted
    }

    public mutating func reset() { attempted.removeAll() }
}
