import AppKit
import FujiCore
import Observation
import ServiceManagement
import SwiftUI
import UserNotifications

@MainActor @Observable
final class AppModel {
    enum Phase: String {
        case searching = "Searching", discovered = "Camera discovered", waiting = "Waiting for camera"
        case connecting = "Connecting", connected = "Connected", scanning = "Scanning photographs"
        case downloading = "Downloading", disconnected = "Disconnected", error = "Error"
    }

    var preferences: Preferences { didSet { persist() } }
    var phase: Phase = .searching
    var camera: Camera?
    var preview: ImportPreview?
    var progress: ImportProgress?
    var note = ""
    var logs: [String] = []
    var sessions: [HistorySession] = []
    var historyError: String?
    var loginStatus = SMAppService.mainApp.status
    var retryFiles: [CameraFile] = []
    var availableModes: [ConnectionMode] { demoLaunch ? [.simulated] : [.wifi, .autoSave] }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let demoLaunch: Bool
    @ObservationIgnored private var provider: any CameraProvider
    @ObservationIgnored private var monitor: Task<Void, Never>?
    @ObservationIgnored private var importer: Task<Void, Never>?
    @ObservationIgnored private var refresh: Task<Void, Never>?
    @ObservationIgnored private var engine: ImportEngine?
    @ObservationIgnored private var files: [CameraFile] = []
    @ObservationIgnored private var automatic = AutomaticImport()
    @ObservationIgnored private var connectionVersion = UUID()
    @ObservationIgnored private var forceConnect = false
    @ObservationIgnored private var scanRequested = false
    @ObservationIgnored private var paused = false
    @ObservationIgnored private var allowRegistrationUntil: Date?
    @ObservationIgnored private var lastProgress: ContinuousClock.Instant?

    init() {
        let demo = ProcessInfo.processInfo.arguments.contains("--simulate")
        demoLaunch = demo
        defaults = demo ? (UserDefaults(suiteName: "com.kunin.fujisync.demo") ?? .standard) : .standard
        preferences = Preferences.load(from: defaults)
        provider = SimulatedProvider()
        if demo {
            if preferences.destination == Preferences.defaultDestination,
               let pictures = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first {
                let demoFolder = pictures.appendingPathComponent("FujiSync Demo", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: demoFolder, withIntermediateDirectories: true)
                    preferences.destination = demoFolder.path
                } catch {
                    note = error.localizedDescription
                }
            }
            preferences.mode = .simulated
        } else if preferences.mode == .simulated {
            preferences.mode = .wifi
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        do {
            let history = try HistoryStore(url: support.appendingPathComponent(demo ? "FujiSync Demo/history.sqlite" : "FujiSync/history.sqlite"))
            engine = ImportEngine(history: history)
        } catch {
            phase = .error
            historyError = error.localizedDescription
            note = error.localizedDescription
        }
        provider = makeProvider()
        if engine != nil { monitor = Task { [weak self] in await self?.watch() } }
    }

    var canDownload: Bool {
        phase == .connected && importer == nil && (preview.map { !$0.files.isEmpty || !$0.duplicates.isEmpty } ?? false)
    }
    var activeImport: Bool { importer != nil }

    private func makeProvider() -> any CameraProvider {
        if preferences.mode == .simulated { return SimulatedProvider() }
        return LibFujiProvider(mode: preferences.mode, address: preferences.address, client: preferences.clientName,
                               registrationUntil: allowRegistrationUntil) {
            [weak self] line in
            Task { @MainActor in self?.log(line) }
        }
    }

    func changeMode(_ value: ConnectionMode) {
        guard preferences.mode != value else { return }
        preferences.mode = value
        restart(force: false)
    }

    func connect() {
        if camera != nil && phase == .connected {
            scanRequested = true
            return
        }
        restart(force: true)
    }

    func pair() {
        guard !activeImport, !demoLaunch else { return }
        preferences.mode = .autoSave
        allowRegistrationUntil = Date().addingTimeInterval(120)
        restart(force: true)
    }

    func disconnect() {
        stopWork()
        paused = true
        phase = .disconnected
        note = ""
    }

    private func restart(force: Bool) {
        guard engine != nil, !activeImport else { return }
        stopWork()
        paused = false
        forceConnect = force
        provider = makeProvider()
        monitor = Task { [weak self] in await self?.watch() }
    }

    private func stopWork() {
        connectionVersion = UUID()
        monitor?.cancel()
        refresh?.cancel()
        importer?.cancel()
        let previous = provider
        Task { await previous.disconnect() }
        camera = nil
        preview = nil
        files = []
        retryFiles = []
    }

    func forget(_ item: Camera) {
        preferences.cameras.removeAll { $0.id == item.id && $0.mode == item.mode }
        if camera?.id == item.id, !activeImport { disconnect() }
    }

    func filtersChanged() {
        guard !activeImport, let camera, let engine else { return }
        if phase != .connected { return }
        refresh?.cancel()
        let selection = preferences.filters
        let objects = files
        let version = connectionVersion
        preview = nil
        refresh = Task {
            do {
                let updated = try await engine.preview(files: objects, camera: camera, filters: selection)
                if !Task.isCancelled, version == connectionVersion { preview = updated }
            } catch {
                if !Task.isCancelled { report(error) }
            }
        }
    }

    func setAutomatic(_ enabled: Bool) {
        preferences.automatic = enabled
        if enabled {
            if phase == .connected { scanRequested = true }
            if preferences.notifications { requestNotificationPermission() }
        }
    }

    func setNotifications(_ enabled: Bool) {
        preferences.notifications = enabled
        if enabled { requestNotificationPermission() }
    }

    private func requestNotificationPermission() {
        Task {
            do {
                let allowed = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
                if !allowed { note = "Allow FujiSync notifications in System Settings." }
            } catch { report(error) }
        }
    }

    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginStatus = SMAppService.mainApp.status
        } catch { report(error) }
    }

    func applyPreset(_ id: UUID) {
        guard let preset = preferences.presets.first(where: { $0.id == id }) else { return }
        preferences.filters = preset.filters
        filtersChanged()
    }

    func savePreset(_ name: String) {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        if let index = preferences.presets.firstIndex(where: { $0.name.caseInsensitiveCompare(title) == .orderedSame }) {
            preferences.presets[index].filters = preferences.filters
        } else {
            preferences.presets.append(FilterPreset(name: title, filters: preferences.filters))
        }
    }

    func removePreset(_ id: UUID) {
        preferences.presets.removeAll { $0.id == id }
        if preferences.defaultPreset == id { preferences.defaultPreset = nil }
    }

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = URL(fileURLWithPath: preferences.destination)
        panel.prompt = "Choose"
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url { preferences.destination = url.path }
    }

    func download(retry: Bool = false) {
        guard phase == .connected, importer == nil else { return }
        if retry {
            let current = files.filter { item in
                retryFiles.contains { original in
                    if let key = original.retryKey { return key == item.retryKey }
                    return original.id == item.id && original.filename == item.filename
                }
            }
            guard !current.isEmpty else { note = "Rescan the photographs or reconnect the camera before retrying."; return }
            startImport(ImportPreview(files: current, duplicates: [], undated: 0), automatic: false)
        } else if let preview { startImport(preview, automatic: false) }
    }

    func cancelImport() { importer?.cancel() }

    func quit() {
        let pending = importer
        stopWork()
        Task {
            await pending?.value
            NSApp.terminate(nil)
        }
    }

    private func startImport(_ selection: ImportPreview, automatic: Bool) {
        guard let engine, let camera, importer == nil else { return }
        let prefs = preferences
        let currentProvider = provider
        let version = connectionVersion
        phase = .downloading
        progress = nil
        lastProgress = nil
        retryFiles = []
        importer = Task {
            var cancelled = false
            do {
                let result = try await engine.run(selection, provider: currentProvider, camera: camera,
                                                   preferences: prefs, automatic: automatic) { [weak model = self] event in
                    Task { @MainActor in
                        guard let model, model.connectionVersion == version, model.activeImport else { return }
                        model.update(event)
                    }
                }
                cancelled = result.cancelled
                if connectionVersion == version {
                    retryFiles = result.retryFiles
                    var summary = "Imported \(result.imported), skipped \(result.duplicates) duplicates, failed \(result.failureCount)."
                    if result.filtered > 0 { summary += " \(result.filtered) excluded by original capture date." }
                    if cancelled { summary = "Import cancelled. " + summary }
                    note = summary
                    log(summary)
                    for failure in result.errors { log(failure) }
                    if !result.errors.isEmpty { note += " " + result.errors[0] }
                    if !cancelled && prefs.notifications && (result.imported > 0 || result.failureCount > 0) {
                        await notify(summary)
                    }
                }
            } catch {
                if connectionVersion == version { report(error) }
            }
            importer = nil
            guard connectionVersion == version else { return }
            progress = nil
            if cancelled { await currentProvider.disconnect() }
            phase = .connected
            scanRequested = true
        }
    }

    private func update(_ event: ImportEvent) {
        switch event {
        case .reconnecting(let filename):
            note = "Reconnecting for " + filename
            log(note)
        case .progress(let update):
            let now = ContinuousClock.now
            if update.fileBytes == 0 || lastProgress.map({ $0.duration(to: now) >= .milliseconds(90) }) ?? true {
                progress = update
                lastProgress = now
            }
        }
    }

    private func watch() async {
        let version = connectionVersion
        let provider = self.provider
        let initialMode = preferences.mode
        let explicit = forceConnect
        forceConnect = false
        var attemptedExplicitly = false
        while !Task.isCancelled && !paused && connectionVersion == version {
            do {
                if activeImport {
                    try await Task.sleep(for: .milliseconds(450))
                    continue
                }
                if let camera {
                    if scanRequested {
                        scanRequested = false
                        try await scan(camera, provider: provider, version: version)
                    } else {
                        try await provider.heartbeat()
                    }
                } else {
                    switch initialMode {
                    case .wifi:
                        let saved = preferences.cameras.contains { $0.mode == .wifi }
                        if explicit && !attemptedExplicitly {
                            attemptedExplicitly = true
                            let host = preferences.address.isEmpty ? LibFujiProvider.defaultAddress : preferences.address
                            try await establish(Camera(id: "endpoint:" + host, name: "Camera Wi-Fi", model: "Fujifilm", address: host, mode: .wifi),
                                                provider: provider, version: version)
                        } else if saved || preferences.address.isEmpty {
                            // Discovery uses the local route. First connection still requires Connect to confirm the camera.
                            if case .found(let candidate) = try await provider.discover() {
                                if saved {
                                    try await establish(candidate, provider: provider, version: version)
                                } else {
                                    phase = .discovered
                                }
                            } else if phase != .error { phase = .waiting }
                        } else if phase != .error { phase = .waiting }
                    case .autoSave, .simulated:
                        if phase != .error { phase = .waiting }
                        let discovery = try await provider.discover()
                        guard connectionVersion == version, !Task.isCancelled else { return }
                        switch discovery {
                        case .registered(let registered):
                            allowRegistrationUntil = nil
                            remember(registered)
                            phase = .discovered
                            note = "Registered \(registered.name). Start PC AutoSave from the camera’s playback menu."
                            log(note)
                        case .found(let candidate):
                            try await establish(candidate, provider: provider, version: version)
                        case .waiting: break
                        }
                    }
                }
                try await Task.sleep(for: .seconds(initialMode == .autoSave && camera == nil ? 1 : 3))
            } catch is CancellationError { return }
            catch {
                guard connectionVersion == version, !Task.isCancelled else { return }
                if phase == .connected || phase == .scanning { phase = .disconnected }
                else { phase = .error }
                note = error.localizedDescription
                log(note)
                camera = nil
                preview = nil
                files = []
                scanRequested = false
                await provider.disconnect()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func establish(_ candidate: Camera, provider: any CameraProvider, version: UUID) async throws {
        phase = .connecting
        let found = try await provider.connect(to: candidate)
        guard connectionVersion == version, !Task.isCancelled else { throw CancellationError() }
        let registered = preferences.cameras.contains {
            $0.id == found.id || (!$0.id.hasPrefix("fuji-serial:") && $0.name == found.name &&
                                  $0.mode == found.mode && $0.address == found.address)
        }
        remember(found)
        camera = found
        retryFiles = []
        note = ""
        log("Session open with \(found.name) over \(found.mode.title).")
        if preferences.automatic, let preset = preferences.defaultPreset,
           let filters = preferences.presets.first(where: { $0.id == preset })?.filters {
            preferences.filters = filters
        }
        try await scan(found, provider: provider, version: version, automaticallyIfRegistered: registered || found.mode == .simulated)
    }

    private func scan(_ camera: Camera, provider: any CameraProvider, version: UUID,
                      automaticallyIfRegistered: Bool = true) async throws {
        guard let engine else { return }
        phase = .scanning
        let objects = try await provider.files(timezone: preferences.cameraTimezone)
        guard connectionVersion == version else { throw CancellationError() }
        files = objects
        let selection = try await engine.preview(files: objects, camera: camera, filters: preferences.filters)
        guard connectionVersion == version else { throw CancellationError() }
        preview = selection
        phase = .connected
        if automatic.shouldStart(enabled: preferences.automatic, registered: automaticallyIfRegistered, camera: camera, preview: selection) {
            startImport(selection, automatic: true)
        }
    }

    private func remember(_ item: Camera) {
        guard item.mode != .simulated else { return }
        preferences.cameras.removeAll { $0.mode == item.mode && ($0.id == item.id || $0.name == item.name) }
        preferences.cameras.append(item)
    }

    private func notify(_ summary: String) async {
        let content = UNMutableNotificationContent()
        content.title = "FujiSync import"
        content.body = summary
        do {
            let center = UNUserNotificationCenter.current()
            let authorization = await center.notificationSettings().authorizationStatus
            guard authorization == .authorized || authorization == .provisional else { return }
            try await center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        } catch { log(error.localizedDescription) }
    }

    func loadSessions() async {
        guard let engine else { return }
        do { sessions = try await engine.history.sessions() }
        catch { historyError = error.localizedDescription }
    }

    func loadRecords(_ session: String) async -> [HistoryRecord] {
        guard let engine else { return [] }
        do { return try await engine.history.records(session: session) }
        catch { historyError = error.localizedDescription; return [] }
    }

    func exportDiagnostics() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "FujiSync-Diagnostics.txt"
        NSApp.activate()
        if panel.runModal() == .OK, let url = panel.url {
            let reportText = ["FujiSync \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "")",
                              ProcessInfo.processInfo.operatingSystemVersionString, "Connection: " + preferences.mode.title,
                              "Status: " + phase.rawValue, camera?.capabilities ?? "No transfer session.", ""] + logs
            do { try reportText.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8) }
            catch { report(error) }
        }
    }

    private func persist() {
        do { try preferences.save(to: defaults) }
        catch { report(error) }
    }

    private func report(_ error: Error) {
        note = error.localizedDescription
        log(note)
    }

    private func log(_ message: String) {
        let line = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.isEmpty { return }
        logs.append("\(Date().formatted(date: .omitted, time: .standard))  \(line)")
        if logs.count > 240 { logs.removeFirst(logs.count - 240) }
    }
}
