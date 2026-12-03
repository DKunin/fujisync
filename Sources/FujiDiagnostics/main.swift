import Darwin
import Foundation
import FujiCore

private let usage = """
Usage: fuji-diagnostics <discover|pair|connect|list|download> [options]
  --mode wifi|autosave|simulated    Connection mode (default: wifi)
  --address IPv4                  Manual camera IP (Wi-Fi; default: camera access point)
  --client NAME                   Stable PC AutoSave importer name (default: FujiSyncCLI)
  --wait SECONDS                  Discovery timeout (default: 30)
  --timezone IANA                 Camera timezone (default: Mac timezone)
  --destination DIR               Existing download directory (required for download)
  --history FILE                  Override the local diagnostics history database
  --all                           Include every capture date
  --videos                        Include video files
  --handle NUMBER                 Download only this enumerated object handle
  --fault interruptOnce|fail      Simulated transfer fault
"""

private struct UsageError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

@main
struct FujiDiagnostics {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.isEmpty || arguments.contains("--help") || arguments.contains("-h") {
            print(usage)
            return
        }
        let operation = Task { try await run(arguments) }
        signal(SIGINT, SIG_IGN)
        let interrupt = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
        interrupt.setEventHandler { operation.cancel() }
        interrupt.resume()
        do { try await operation.value }
        catch is CancellationError { stderrLine("Cancelled."); exit(130) }
        catch {
            stderrLine(error.localizedDescription)
            if error is UsageError { stderrLine(usage) }
            exit(1)
        }
    }

    private static func run(_ arguments: [String]) async throws {
        let command = arguments[0]
        guard ["discover", "pair", "connect", "list", "download"].contains(command) else {
            throw UsageError("Unknown command: " + command)
        }
        let flags: Set<String> = ["--all", "--videos"]
        let keys: Set<String> = ["--mode", "--address", "--client", "--wait", "--timezone", "--destination", "--handle", "--fault", "--history"]
        var options: [String: String] = [:]
        var rest = arguments.dropFirst()
        while let key = rest.popFirst() {
            if flags.contains(key) { options[key] = "yes" }
            else if keys.contains(key), let value = rest.popFirst(), !value.hasPrefix("--") { options[key] = value }
            else { throw UsageError("Unknown or incomplete option: " + key) }
        }

        let mode: ConnectionMode = switch options["--mode"]?.lowercased() ?? "wifi" {
        case "wifi": .wifi
        case "autosave": .autoSave
        case "simulated": .simulated
        default: throw UsageError("Choose wifi, autosave, or simulated.")
        }
        guard command != "pair" || mode == .autoSave else { throw UsageError("pair requires --mode autosave.") }
        guard let wait = Int(options["--wait"] ?? "30"), (1...600).contains(wait) else {
            throw UsageError("Choose a wait between 1 and 600 seconds.")
        }
        let timezone: TimeZone
        if let name = options["--timezone"] {
            guard let zone = TimeZone(identifier: name) else { throw UsageError("Invalid timezone identifier.") }
            timezone = zone
        } else {
            timezone = .current
        }
        let fault: SimulatedProvider.Fault
        if let raw = options["--fault"] {
            guard mode == .simulated, let parsed = SimulatedProvider.Fault(rawValue: raw) else {
                throw UsageError("Use interruptOnce or fail with simulated mode.")
            }
            fault = parsed
        } else {
            fault = .none
        }
        let provider: any CameraProvider
        let address = options["--address"] ?? ""
        if !address.isEmpty {
            var ipv4 = in_addr()
            guard mode == .wifi, inet_pton(AF_INET, address, &ipv4) == 1 else {
                throw UsageError("--address requires an IPv4 address and Wi-Fi mode.")
            }
        }
        if mode == .simulated {
            provider = SimulatedProvider(fault: fault)
        } else {
            provider = LibFujiProvider(mode: mode, address: address, client: options["--client"] ?? "FujiSyncCLI",
                                       registrationUntil: command == "pair" ? Date().addingTimeInterval(Double(wait)) : nil,
                                       log: { stderrLine($0) })
        }

        do {
            try await perform(command, using: provider, mode: mode, address: address, wait: wait,
                              timezone: timezone, options: options)
            await provider.disconnect()
        } catch {
            await provider.disconnect()
            throw error
        }
    }

    private static func perform(_ command: String, using provider: any CameraProvider, mode: ConnectionMode,
                                address: String, wait: Int, timezone: TimeZone,
                                options: [String: String]) async throws {
        let candidate: Camera
        if mode == .wifi, command != "discover" {
            candidate = Camera(id: "endpoint", name: "Camera Wi-Fi", model: "Fujifilm",
                               address: address.isEmpty ? LibFujiProvider.defaultAddress : address, mode: .wifi)
        } else {
            let discovery = try await withThrowingTaskGroup(of: Discovery.self) { tasks in
                tasks.addTask {
                    while true {
                        try Task.checkCancellation()
                        let candidate = try await provider.discover()
                        if case .waiting = candidate {
                            try await Task.sleep(for: .milliseconds(300))
                        } else { return candidate }
                    }
                }
                tasks.addTask {
                    try await Task.sleep(for: .seconds(wait))
                    throw CameraError.unsupported("No camera request arrived within \(wait) seconds.")
                }
                defer { tasks.cancelAll() }
                return try await tasks.next() ?? .waiting
            }
            switch discovery {
            case .registered(let camera):
                print("Registered: \(camera.name) (\(camera.model)). Run PC AutoSave again from Playback.")
                return
            case .found(let camera): candidate = camera
            case .waiting: throw CameraError.disconnected
            }
        }
        if command == "pair" { throw CameraError.unsupported("The camera requested an import. Open PC AUTO SAVE SETTING to register this client.") }
        if command == "discover" {
            print("Discovered endpoint: \(candidate.name)  \(candidate.address)  \(mode.title). Start a session to confirm identity.")
            return
        }
        let camera = try await provider.connect(to: candidate)
        print("Connected: \(camera.name)  \(camera.model)  \(camera.mode.title)")
        print(camera.capabilities)
        if command == "connect" { return }

        let objects = try await provider.files(timezone: timezone)
        if command == "list" {
            for file in objects {
                let date = file.captureDate.map { $0.ISO8601Format() } ?? "undated"
                let bytes = file.bytes.map(String.init) ?? "?"
                print("\(file.id)\t\(file.filename)\t\(bytes)\t\(date)\t\(file.captureSource.rawValue)")
            }
            print("\(objects.count) camera objects.")
            return
        }
        guard let path = options["--destination"] else { throw UsageError("download requires --destination.") }
        let destination = URL(fileURLWithPath: NSString(string: path).expandingTildeInPath, isDirectory: true)
        guard (try? destination.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CameraError.destinationUnavailable
        }
        var preferences = Preferences()
        preferences.destination = destination.path
        preferences.timezoneIdentifier = timezone.identifier
        preferences.filters.date = options["--all"] == nil ? .today : .all
        if options["--videos"] != nil { preferences.filters.kinds.insert(.video) }
        var selected = objects
        if let handle = options["--handle"] {
            guard let id = UInt32(handle), let file = objects.first(where: { $0.id == id }) else {
                throw UsageError("The handle is absent from the current camera session.")
            }
            preferences.filters.date = .all
            preferences.filters.kinds = [file.kind]
            selected = [file]
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let suffix = mode == .simulated ? "-simulated" : ""
        let historyURL = options["--history"].map { URL(fileURLWithPath: NSString(string: $0).expandingTildeInPath) }
            ?? appSupport.appendingPathComponent("FujiSync CLI/history\(suffix).sqlite")
        let history = try HistoryStore(url: historyURL)
        let engine = ImportEngine(history: history)
        let preview = try await engine.preview(files: selected, camera: camera, filters: preferences.filters)
        print("\(preview.files.count) eligible, \(preview.estimatedBytes) estimated bytes, \(preview.duplicates.count) known duplicates.")
        if preview.files.isEmpty && preview.duplicates.isEmpty { return }
        let progress = ProgressPrinter()
        let outcome = try await engine.run(preview, provider: provider, camera: camera, preferences: preferences) { event in
            switch event {
            case .progress(let update): progress.write(update)
            case .reconnecting(let filename): stderrLine("Reconnecting for " + filename)
            }
        }
        print("Imported \(outcome.imported), duplicates \(outcome.duplicates), filtered \(outcome.filtered), failed \(outcome.failureCount).")
        if outcome.cancelled { throw CancellationError() }
        if outcome.failureCount > 0 { throw CameraError.unsupported(outcome.errors.joined(separator: "\n")) }
    }
}

private final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var last = ContinuousClock.now
    func write(_ value: ImportProgress) {
        lock.withLock {
            let now = ContinuousClock.now
            if value.fileBytes == 0 || last.duration(to: now) > .milliseconds(350) || value.fileBytes == value.expectedFileBytes {
                stderrLine("[\(value.index)/\(value.count)] \(value.filename) \(value.fileBytes)/\(value.expectedFileBytes.map(String.init) ?? "?") bytes")
                last = now
            }
        }
    }
}

private func stderrLine(_ line: String) {
    FileHandle.standardError.write(Data((line + "\n").utf8))
}
