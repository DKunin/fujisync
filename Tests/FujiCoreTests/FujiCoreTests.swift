import Foundation
import XCTest
@testable import FujiCore

final class FujiCoreTests: XCTestCase {
    func testTodayUsesMacCalendarAndHonorsCameraTimezone() throws {
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))
        let west = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = west
        let now = try XCTUnwrap(CaptureMetadata.cameraDate("20261203T100000Z", timezone: west))
        XCTAssertFalse(Filters().matchesDate(CaptureMetadata.cameraDate("20261203T000000", timezone: utc),
                                             now: now, lastImport: nil, calendar: calendar))
        XCTAssertTrue(Filters().matchesDate(CaptureMetadata.cameraDate("20261203T000000", timezone: west),
                                            now: now, lastImport: nil, calendar: calendar))
        XCTAssertEqual(CaptureMetadata.cameraDate("20261203T000000.5-0800", timezone: utc),
                       CaptureMetadata.cameraDate("20261203T080000.5Z", timezone: west))
        XCTAssertNil(CaptureMetadata.cameraDate("20260230T100000", timezone: west))
        XCTAssertNil(CaptureMetadata.cameraDate("20260308T023000", timezone: west))
    }

    func testFiltersCombineAndUnimportedForcesDuplicateSkipping() {
        let now = Date()
        var filters = Filters()
        XCTAssertTrue(filters.matches(file(), now: now, lastImport: nil, calendar: .current))
        XCTAssertFalse(filters.matches(file(kind: .video), now: now, lastImport: nil, calendar: .current))
        filters.kinds = [.jpeg]
        filters.protection = .protected
        filters.minimumBytes = 10
        filters.maximumBytes = 20
        filters.filenamePattern = "DSCF????.jPg"
        XCTAssertTrue(filters.matches(file(), now: now, lastImport: nil, calendar: .current))
        XCTAssertFalse(filters.matches(file(bytes: nil), now: now, lastImport: nil, calendar: .current))
        XCTAssertFalse(filters.matches(file(name: "DSCF1.JPG"), now: now, lastImport: nil, calendar: .current))
        XCTAssertFalse(filters.matches(file(date: nil), now: now, lastImport: nil, calendar: .current))
        filters.date = .unimported
        filters.skipImported = false
        XCTAssertTrue(filters.skipsDuplicates)
        XCTAssertTrue(filters.matches(file(date: nil), now: now, lastImport: nil, calendar: .current))
    }

    func testDatePresetsRespectCalendarBoundariesAndLastSuccessfulImport() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let now = try XCTUnwrap(CaptureMetadata.cameraDate("20260309T120000", timezone: calendar.timeZone))
        let yesterday = try XCTUnwrap(CaptureMetadata.cameraDate("20260308T235959", timezone: calendar.timeZone))
        let today = calendar.startOfDay(for: now)
        var filters = Filters()
        filters.date = .yesterday
        XCTAssertTrue(filters.matchesDate(yesterday, now: now, lastImport: nil, calendar: calendar))
        XCTAssertFalse(filters.matchesDate(today, now: now, lastImport: nil, calendar: calendar))
        filters.date = .custom
        filters.from = yesterday
        filters.through = yesterday
        XCTAssertTrue(filters.matchesDate(yesterday, now: now, lastImport: nil, calendar: calendar))
        XCTAssertFalse(filters.matchesDate(today, now: now, lastImport: nil, calendar: calendar))
        filters.date = .sinceImport
        XCTAssertTrue(filters.matchesDate(today, now: now, lastImport: today, calendar: calendar))
        XCTAssertFalse(filters.matchesDate(yesterday, now: now, lastImport: today, calendar: calendar))
        filters.date = .threeDays
        let start = try XCTUnwrap(calendar.date(byAdding: .day, value: -2, to: today))
        XCTAssertTrue(filters.matchesDate(start, now: now, lastImport: nil, calendar: calendar))
        XCTAssertFalse(filters.matchesDate(start.addingTimeInterval(-1), now: now, lastImport: nil, calendar: calendar))
    }

    func testImportDeduplicatesByMetadataAndChecksumAndPersistsHistory() async throws {
        let fixture = try Fixture()
        let provider = SimulatedProvider()
        let camera = try await provider.connect(to: .simulated)
        let files = try await provider.files(timezone: .current)
        let selection = try await fixture.preview(files)
        XCTAssertEqual(selection.files.count, 3)
        let outcome = try await fixture.engine.run(selection, provider: provider, camera: camera, preferences: fixture.preferences)
        XCTAssertEqual(outcome.imported, 2)
        XCTAssertEqual(outcome.duplicates, 1)
        XCTAssertEqual(outcome.failureCount, 0)
        let reopened = try HistoryStore(url: fixture.historyURL)
        let sessions = try await reopened.sessions()
        let session = try XCTUnwrap(sessions.first)
        XCTAssertEqual(session.bytes, 1_152_000)
        let records = try await reopened.records(session: session.id)
        XCTAssertEqual(records.filter { $0.status == .imported }.count, 2)
        XCTAssertEqual(records.filter { $0.status == .duplicate }.first?.checksum, records.first?.checksum)
        XCTAssertNotNil(records.first?.captureDate)
        let again = try await fixture.preview(files)
        XCTAssertTrue(again.files.isEmpty)
        XCTAssertEqual(again.duplicates.count, 3)
        let last = try await reopened.lastSuccessfulImport(cameraID: camera.id)
        XCTAssertNotNil(last)
        XCTAssertFalse(fixture.hasPartial)
    }

    func testCollisionKeepsTheOriginalAndGroupsRAWAndJPEG() async throws {
        var fixture = try Fixture()
        fixture.preferences.folderStructure = .single
        let existing = fixture.output.appendingPathComponent("DSCF0001.JPG")
        try Data("keep me".utf8).write(to: existing)
        let provider = SimulatedProvider()
        let camera = try await provider.connect(to: .simulated)
        let objects = try await provider.files(timezone: .current)
        let originals = objects.filter { $0.id == 1 || $0.id == 2 }
        let preview = try await fixture.preview(originals)
        let outcome = try await fixture.engine.run(preview, provider: provider, camera: camera, preferences: fixture.preferences)
        XCTAssertEqual(outcome.imported, 2)
        XCTAssertEqual(try String(contentsOf: existing, encoding: .utf8), "keep me")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("2/DSCF0001.JPG").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.output.appendingPathComponent("2/DSCF0001.RAF").path))
    }

    func testInterruptionReconnectsAndRestartsWithoutPublishingPartialBytes() async throws {
        let fixture = try Fixture()
        let provider = SimulatedProvider(fault: .interruptOnce)
        let camera = try await provider.connect(to: .simulated)
        let files = try await provider.files(timezone: .current)
        let preview = try await fixture.preview(Array(files.prefix(1)))
        let outcome = try await fixture.engine.run(preview, provider: provider, camera: camera, preferences: fixture.preferences)
        let connections = await provider.connections
        XCTAssertEqual(connections, 2)
        XCTAssertEqual(outcome.imported, 1)
        XCTAssertEqual(outcome.bytes, 384_000)
        XCTAssertFalse(fixture.hasPartial)
    }

    func testFailedTransferLeavesNoPublishedFileOrLastSuccessfulImport() async throws {
        let fixture = try Fixture()
        let provider = SimulatedProvider(fault: .fail)
        let camera = try await provider.connect(to: .simulated)
        let objects = try await provider.files(timezone: .current)
        let selection = try await fixture.preview(Array(objects.prefix(1)))
        let outcome = try await fixture.engine.run(selection, provider: provider, camera: camera, preferences: fixture.preferences)
        XCTAssertEqual(outcome.failureCount, 1)
        XCTAssertEqual(outcome.retryFiles.count, 1)
        let sessions = try await fixture.history.sessions()
        let session = try XCTUnwrap(sessions.first)
        let records = try await fixture.history.records(session: session.id)
        XCTAssertEqual(records.first?.status, .failed)
        let last = try await fixture.history.lastSuccessfulImport(cameraID: camera.id)
        XCTAssertNil(last)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path), [])
    }

    func testCancellationCleansUpTemporaryFile() async throws {
        let fixture = try Fixture()
        let provider = SimulatedProvider()
        let camera = try await provider.connect(to: .simulated)
        let objects = try await provider.files(timezone: .current)
        let preview = try await fixture.preview(Array(objects.prefix(1)))
        let task = Task {
            try await fixture.engine.run(preview, provider: provider, camera: camera, preferences: fixture.preferences)
        }
        try await Task.sleep(for: .milliseconds(70))
        task.cancel()
        let result = try await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.output.path), [])
    }

    func testAutomaticImportGatesRepeatedRunsAndRecordsSessionKind() async throws {
        let fixture = try Fixture()
        let provider = SimulatedProvider()
        let camera = try await provider.connect(to: .simulated)
        let files = try await provider.files(timezone: .current)
        let preview = try await fixture.preview(Array(files.prefix(1)))
        var automatic = AutomaticImport()
        XCTAssertFalse(automatic.shouldStart(enabled: false, registered: true, camera: camera, preview: preview))
        XCTAssertFalse(automatic.shouldStart(enabled: true, registered: false, camera: camera, preview: preview))
        XCTAssertTrue(automatic.shouldStart(enabled: true, registered: true, camera: camera, preview: preview))
        XCTAssertFalse(automatic.shouldStart(enabled: true, registered: true, camera: camera, preview: preview))
        _ = try await fixture.engine.run(preview, provider: provider, camera: camera,
                                         preferences: fixture.preferences, automatic: true)
        let sessions = try await fixture.history.sessions()
        XCTAssertEqual(sessions.first?.automatic, true)
    }

    func testConfigurationPersistence() throws {
        let suite = "FujiSyncTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let initial = Preferences.load(from: defaults)
        XCTAssertEqual(initial.filters.date, .today)
        XCTAssertEqual(initial.filters.kinds, [.raw, .jpeg])
        XCTAssertTrue(initial.filters.skipImported)
        XCTAssertFalse(initial.automatic)
        var changed = initial
        changed.automatic = true
        changed.mode = .autoSave
        changed.timezoneIdentifier = "Asia/Tokyo"
        changed.presets = [FilterPreset(name: "7 days", filters: .init())]
        changed.defaultPreset = changed.presets[0].id
        try changed.save(to: defaults)
        let recovered = Preferences.load(from: defaults)
        XCTAssertTrue(recovered.automatic)
        XCTAssertEqual(recovered.defaultPreset, changed.defaultPreset)
        XCTAssertEqual(recovered.clientName, changed.clientName)
        XCTAssertEqual(recovered.mode, .autoSave)
        XCTAssertEqual(recovered.cameraTimezone.identifier, "Asia/Tokyo")
    }

    private func file(name: String = "DSCF0001.JPG", kind: MediaKind = .jpeg,
                      bytes: Int64? = 15, date: Date? = Date()) -> CameraFile {
        CameraFile(id: 1, filename: name, kind: kind, bytes: bytes, captureDate: date, protected: true)
    }
}

private struct Fixture {
    let directory: URL
    let historyURL: URL
    let output: URL
    let history: HistoryStore
    let engine: ImportEngine
    var preferences = Preferences()

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("FujiSyncTests-" + UUID().uuidString)
        historyURL = directory.appendingPathComponent("history.sqlite")
        output = directory.appendingPathComponent("photos")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        history = try HistoryStore(url: historyURL)
        engine = ImportEngine(history: history)
        preferences.destination = output.path
    }

    var hasPartial: Bool {
        (try? FileManager.default.contentsOfDirectory(atPath: output.path))?.contains { $0.hasSuffix(".part") } ?? false
    }

    func preview(_ files: [CameraFile]) async throws -> ImportPreview {
        try await engine.preview(files: files, camera: .simulated, filters: preferences.filters)
    }
}
