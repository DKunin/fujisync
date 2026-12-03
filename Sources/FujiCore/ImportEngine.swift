import CryptoKit
import Darwin
import Foundation

public struct ImportPreview: Sendable {
    public var files: [CameraFile]
    public var duplicates: [CameraFile]
    public var undated: Int
    public var estimatedBytes: Int64 { files.reduce(0) { $0 + ($1.bytes ?? 0) } }
    public var missingSizes: Int { files.filter { $0.bytes == nil }.count }

    public init(files: [CameraFile], duplicates: [CameraFile], undated: Int) {
        self.files = files
        self.duplicates = duplicates
        self.undated = undated
    }
}

public struct ImportProgress: Sendable {
    public var filename: String
    public var index: Int
    public var count: Int
    public var fileBytes: Int64
    public var expectedFileBytes: Int64?
    public var overall: Double
    public var bytesPerSecond: Double
    public var remainingSeconds: Double?
}

public struct ImportOutcome: Sendable {
    public var imported = 0
    public var duplicates = 0
    public var failureCount = 0
    public var filtered = 0
    public var bytes: Int64 = 0
    public var retryFiles: [CameraFile] = []
    public var errors: [String] = []
    public var cancelled = false
}

public enum ImportEvent: Sendable {
    case progress(ImportProgress)
    case reconnecting(String)
}

public actor ImportEngine {
    public let history: HistoryStore
    private var running = false

    public init(history: HistoryStore) { self.history = history }

    public func preview(files: [CameraFile], camera: Camera, filters: Filters,
                        now: Date = Date(), calendar: Calendar = .current) async throws -> ImportPreview {
        let last = try await history.lastSuccessfulImport(cameraID: camera.id)
        let known = filters.skipsDuplicates ? try await history.knownFingerprints(cameraID: camera.id) : [:]
        var result = ImportPreview(files: [], duplicates: [], undated: files.count { $0.captureDate == nil })
        for file in files where filters.matches(file, now: now, lastImport: last, calendar: calendar) {
            if let key = file.fingerprint, known[key] != nil {
                result.duplicates.append(file)
            } else {
                result.files.append(file)
            }
        }
        return result
    }

    public func run(_ preview: ImportPreview, provider: any CameraProvider, camera: Camera, preferences: Preferences,
                    automatic: Bool = false, now: Date = Date(), calendar: Calendar = .current,
                    event: @escaping @Sendable (ImportEvent) -> Void = { _ in }) async throws -> ImportOutcome {
        guard !running else { throw CameraError.unsupported("An import is already running.") }
        running = true
        defer { running = false }
        let folders = try Destination(preferences: preferences)
        let last = try await history.lastSuccessfulImport(cameraID: camera.id)
        let session = try await history.begin(camera: camera, automatic: automatic, destination: folders.root)
        do {
            let outcome = try await transfer(preview, session: session, provider: provider, camera: camera,
                preferences: preferences, destination: folders, now: now, last: last, calendar: calendar, event: event)
            try await history.finish(session: session)
            return outcome
        } catch {
            try await history.finish(session: session)
            throw error
        }
    }

    private func transfer(_ preview: ImportPreview, session: String, provider: any CameraProvider,
                          camera: Camera, preferences: Preferences, destination: Destination, now: Date,
                          last: Date?, calendar: Calendar,
                          event: @escaping @Sendable (ImportEvent) -> Void) async throws -> ImportOutcome {
        var result = ImportOutcome()
        var groups: [String: URL] = [:]
        var replacementFiles: [CameraFile]?
        var disconnected = false
        var bytesAfter = preview.estimatedBytes
        var unknownSizesAfter = preview.missingSizes
        let related = Dictionary(grouping: preview.files + preview.duplicates, by: Destination.stem)
        for file in preview.duplicates {
            try await history.record(session: session, camera: camera, file: file, status: .duplicate,
                                     detail: "Matched previously imported camera metadata.")
            result.duplicates += 1
        }
        for (index, original) in preview.files.enumerated() {
            if Task.isCancelled {
                try await history.record(session: session, camera: camera, file: original, status: .cancelled)
                result.cancelled = true
                break
            }
            bytesAfter -= original.bytes ?? 0
            if original.bytes == nil { unknownSizesAfter -= 1 }
            let remaining = unknownSizesAfter == 0 ? bytesAfter : nil
            var file = original
            var attempt = 0
            while true {
                let staging: URL
                do { staging = try destination.makeStagingFile() }
                catch {
                    try await history.record(session: session, camera: camera, file: file, status: .failed, detail: error.localizedDescription)
                    throw error
                }
                defer { try? FileManager.default.removeItem(at: staging) }
                do {
                    if disconnected {
                        event(.reconnecting(file.filename))
                        let reconnected = try await reconnect(provider, in: camera.mode, expected: camera)
                        guard reconnected.id == camera.id else {
                            throw CameraError.unsupported("A different camera connected. Select it before importing.")
                        }
                        replacementFiles = try await provider.files(timezone: preferences.cameraTimezone)
                        disconnected = false
                    }
                    if let replacementFiles {
                        guard let key = original.retryKey,
                              let replacement = replacementFiles.first(where: { $0.retryKey == key }) else {
                            throw CameraError.unsupported("The camera object could not be matched after reconnecting.")
                        }
                        file = replacement
                    }

                    let started = ContinuousClock.now
                    let currentFile = file
                    let count = preview.files.count
                    let report: ByteProgress = { received in
                        Self.report(currentFile, index: index, count: count, received: received,
                                    remaining: remaining, started: started, event: event)
                    }
                    report(0)
                    try await provider.download(file, to: staging, progress: report)
                    try Task.checkCancellation()
                } catch {
                    if Task.isCancelled || error is CancellationError {
                        try await history.record(session: session, camera: camera, file: file, status: .cancelled)
                        result.cancelled = true
                        return result
                    }
                    if let error = error as? CameraError, error.connectionLost {
                        disconnected = true
                        await provider.disconnect()
                        if attempt < preferences.retryLimit {
                            attempt += 1
                            try? await Task.sleep(for: .milliseconds(500 * attempt))
                            continue
                        }
                    }
                    try await failure(error, result: &result, session: session, camera: camera, file: file)
                    break
                }

                let fingerprint = original.fingerprint
                let checked: (Int64, String)
                do {
                    checked = try Self.inspect(staging, file: file)
                    if let capture = CaptureMetadata.exifDate(at: staging, timezone: preferences.cameraTimezone) {
                        file.captureDate = capture
                        file.captureSource = .exif
                    }
                } catch {
                    if error is CancellationError {
                        try await history.record(session: session, camera: camera, file: file, status: .cancelled)
                        result.cancelled = true
                        return result
                    }
                    try await failure(error, result: &result, session: session, camera: camera, file: file)
                    break
                }
                file.bytes = checked.0
                let hash = checked.1
                if !preferences.filters.matchesDate(file.captureDate, now: now, lastImport: last, calendar: calendar) {
                    try await history.record(session: session, camera: camera, file: file, status: .filtered,
                                             sha: hash, detail: "Original capture date falls outside the selected dates.")
                    result.filtered += 1
                    break
                }
                if preferences.filters.skipsDuplicates, let path = try await history.duplicate(checksum: hash),
                   (try? Self.inspect(path, file: file).1) == hash {
                    try await history.record(session: session, camera: camera, file: file, status: .duplicate,
                                             path: path, sha: hash, detail: "Identical SHA-256.", fingerprint: fingerprint)
                    result.duplicates += 1
                    break
                }
                if Task.isCancelled {
                    try await history.record(session: session, camera: camera, file: file, status: .cancelled)
                    result.cancelled = true
                    return result
                }

                let final: URL
                do {
                    final = try destination.publish(staging, file: file, camera: camera,
                        related: related[Destination.stem(file)] ?? [], groups: &groups)
                } catch {
                    try await failure(error, result: &result, session: session, camera: camera, file: file)
                    break
                }
                try await history.record(session: session, camera: camera, file: file, status: .imported,
                                         path: final, sha: hash, fingerprint: fingerprint)
                result.bytes += checked.0
                result.imported += 1
                break
            }
        }
        return result
    }

    private func reconnect(_ provider: any CameraProvider, in mode: ConnectionMode, expected: Camera) async throws -> Camera {
        if mode != .autoSave { return try await provider.connect(to: expected) }
        switch try await provider.discover() {
        case .found(let candidate): return try await provider.connect(to: candidate)
        default: throw CameraError.disconnected
        }
    }

    private func failure(_ error: Error, result: inout ImportOutcome, session: String, camera: Camera, file: CameraFile) async throws {
        result.failureCount += 1
        result.retryFiles.append(file)
        if result.errors.count < 8 { result.errors.append("\(file.filename) — \(error.localizedDescription)") }
        try await history.record(session: session, camera: camera, file: file, status: .failed, detail: error.localizedDescription)
    }

    private static func report(_ file: CameraFile, index: Int, count: Int, received: Int64, remaining: Int64?,
                               started: ContinuousClock.Instant, event: @escaping @Sendable (ImportEvent) -> Void) {
        let duration = started.duration(to: .now).components
        let elapsed = Double(duration.seconds) + Double(duration.attoseconds) / 1e18
        let speed = elapsed >= 0.1 ? Double(received) / elapsed : 0
        let fileFraction = file.bytes.map { min(1, Double(received) / Double(max(1, $0))) } ?? 0
        let eta = speed > 0 ? remaining.flatMap { remaining in
            file.bytes.map { Double(max(0, $0 - received) + remaining) / speed }
        } : nil
        event(.progress(ImportProgress(filename: file.filename, index: index + 1, count: count,
            fileBytes: received, expectedFileBytes: file.bytes, overall: (Double(index) + fileFraction) / Double(count),
            bytesPerSecond: speed, remainingSeconds: eta)))
    }

    private static func inspect(_ url: URL, file: CameraFile) throws -> (Int64, String) {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        var size: Int64 = 0
        let first = try input.read(upToCount: 1024 * 1024) ?? Data()
        let valid = switch file.kind {
        case .jpeg: first.starts(with: [0xff, 0xd8, 0xff])
        case .raw: first.starts(with: "FUJIFILMCCD-RAW ".utf8)
        case .video:
            first.starts(with: [0x52, 0x49, 0x46, 0x46]) ||
            ["ftyp", "moov", "mdat", "wide", "free"].contains(String(decoding: first.dropFirst(4).prefix(4), as: UTF8.self))
        }
        guard valid else { throw CameraError.invalidOriginal(file.filename) }
        var chunk = first
        while !chunk.isEmpty {
            try Task.checkCancellation()
            hash.update(data: chunk)
            size += Int64(chunk.count)
            chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
        }
        if let expected = file.bytes, size != expected { throw CameraError.sizeMismatch(file.filename, expected, size) }
        return (size, hash.finalize().map { String(format: "%02x", $0) }.joined())
    }
}

private struct Destination {
    let root: URL
    let structure: FolderStructure
    let pattern: String
    let timezone: TimeZone
    let volume: (any NSCopying & NSObjectProtocol)?

    init(preferences: Preferences) throws {
        let url = URL(fileURLWithPath: preferences.destination, isDirectory: true)
        if url.path == Preferences.defaultDestination {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        root = url.resolvingSymlinksInPath()
        let values = try root.resourceValues(forKeys: [.isDirectoryKey, .volumeIdentifierKey])
        guard values.isDirectory == true else { throw CameraError.destinationUnavailable }
        volume = values.volumeIdentifier
        structure = preferences.folderStructure
        pattern = preferences.folderPattern
        timezone = preferences.cameraTimezone
    }

    func makeStagingFile() throws -> URL {
        let values = try root.resourceValues(forKeys: [.volumeIdentifierKey, .isDirectoryKey])
        guard values.isDirectory == true,
              volume.map({ original in values.volumeIdentifier.map { original.isEqual($0) } == true }) ?? true
        else { throw CameraError.destinationUnavailable }
        let url = root.appendingPathComponent(".FujiSync-\(UUID().uuidString).part")
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        close(fd)
        return url
    }

    static func stem(_ file: CameraFile) -> String {
        (file.filename as NSString).deletingPathExtension.lowercased()
    }

    func publish(_ staging: URL, file: CameraFile, camera: Camera, related: [CameraFile],
                 groups: inout [String: URL]) throws -> URL {
        let name = file.filename
        guard Self.validComponent(name), !name.hasPrefix(".") else { throw CameraError.unsafeFilename(name) }
        let parent = try folder(file: file, camera: camera)
        let key = parent.path + "|" + Self.stem(file)
        let siblings = related.filter {
            $0.filename.caseInsensitiveCompare(name) != .orderedSame &&
            $0.cameraDateKey == file.cameraDateKey && Self.validComponent($0.filename)
        }.map(\.filename)

        for suffix in 1...9999 {
            let previous = groups[key]
            let directory: URL
            if let previous, suffix == 1 { directory = previous }
            else if suffix == 1 { directory = parent }
            else { directory = try safeDirectory(base: parent, component: String(suffix)) }
            let final = directory.appendingPathComponent(name)
            if directory != previous, siblings.contains(where: {
                FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
            }) { continue }
            if renamex_np(staging.path, final.path, UInt32(RENAME_EXCL)) == 0 {
                groups[key] = directory
                return final
            }
            let code = errno
            if code == EEXIST { continue }
            if code == ENOTSUP || code == EINVAL {
                if link(staging.path, final.path) == 0 {
                    groups[key] = directory
                    return final
                }
                if errno == EEXIST { continue }
            }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        throw CocoaError(.fileWriteFileExists)
    }

    private func folder(file: CameraFile, camera: Camera) throws -> URL {
        if structure == .single { return root }
        var components: [String] = []
        if structure == .model {
            components.append(Self.validComponent(camera.model) ? camera.model : "Fujifilm")
        }
        if let capture = file.captureDate {
            let datePattern: String = switch structure {
            case .year: "yyyy"
            case .month: "yyyy/MM"
            case .day, .model: "yyyy/MM/dd"
            case .custom: pattern
            case .single: ""
            }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timezone
            formatter.dateFormat = datePattern
            components += formatter.string(from: capture).components(separatedBy: "/")
        } else {
            components.append("Undated")
        }
        return try components.reduce(root) { try safeDirectory(base: $0, component: $1) }
    }

    private func safeDirectory(base: URL, component: String) throws -> URL {
        guard Self.validComponent(component) else { throw CameraError.unsafeFilename(component) }
        let path = base.appendingPathComponent(component, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
        } catch CocoaError.fileWriteFileExists {}
        let values = try path.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw CameraError.destinationUnavailable }
        return path
    }

    private static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && component != "." && component != ".." &&
        !component.contains("/") && !component.contains(":") && !component.contains("\\") &&
        !component.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
}
