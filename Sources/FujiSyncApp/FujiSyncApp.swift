import AppKit
import FujiCore
import ServiceManagement
import SwiftUI

@main
struct FujiSyncApp: App {
    @State private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuPanel(model: model)
                .environment(model)
                .preferredColorScheme(nil)
        } label: {
            let percent = model.progress.map { Int($0.overall * 100) }
            HStack(spacing: 3) {
                Image(systemName: icon)
                if model.phase == .downloading, let percent { Text("\(percent)%") }
            }
            .accessibilityLabel("FujiSync, \(model.phase.rawValue)")
        }
        .menuBarExtraStyle(.window)

        Window("FujiSync Settings", id: "settings") {
            SettingsPanel(model: model)
                .environment(model)
        }
        .windowResizability(.contentSize)
        .defaultPosition(.center)

        Window("FujiSync Import History", id: "history") {
            HistoryPanel(model: model)
        }
        .defaultSize(width: 760, height: 465)
        .defaultPosition(.center)
    }

    private var icon: String {
        switch model.phase {
        case .connected, .scanning: "camera.badge.ellipsis"
        case .downloading: "arrow.down.circle.fill"
        case .error: "exclamationmark.triangle"
        default: "camera"
        }
    }
}

struct MenuPanel: View {
    @Bindable var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .top) {
                Image(systemName: model.camera == nil ? "camera" : "camera.fill")
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(model.camera == nil ? Color.secondary : Color.accentColor)
                    .frame(width: 30, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.camera?.name ?? "FujiSync").font(.headline)
                    if let camera = model.camera {
                        Text(camera.model + " · " + camera.mode.title).font(.caption).foregroundStyle(.secondary)
                    } else {
                        Text(model.preferences.mode.title).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Text(model.phase.rawValue)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(model.phase == .error ? Color.orange : Color.secondary)
                    .multilineTextAlignment(.trailing)
            }
            if model.camera == nil {
                Text(instructions).font(.callout).foregroundStyle(.secondary)
                HStack {
                    Button(model.preferences.mode == .autoSave ? "Listen for Camera" : "Connect", action: model.connect)
                    if model.preferences.mode == .autoSave { Button("Register This Mac", action: model.pair) }
                }
            }

            Divider()
            FilterFields(filters: $model.preferences.filters, expanded: false)
                .disabled(model.activeImport)
                .onChange(of: model.preferences.filters) { _, _ in model.filtersChanged() }
            HStack {
                Label {
                    Text(URL(fileURLWithPath: model.preferences.destination).lastPathComponent)
                } icon: { Image(systemName: "folder") }
                .lineLimit(1)
                .help(model.preferences.destination)
                Spacer()
                Button("Choose…", action: model.chooseFolder)
                    .disabled(model.activeImport)
            }
            .font(.callout)

            if let progress = model.progress {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(progress.index)/\(progress.count)  \(progress.filename)")
                        .font(.callout.monospacedDigit()).lineLimit(1)
                    ProgressView(value: progress.overall)
                        .accessibilityLabel("Overall transfer progress")
                    if let expected = progress.expectedFileBytes {
                        ProgressView(value: Double(min(progress.fileBytes, expected)), total: Double(max(1, expected)))
                            .controlSize(.small)
                            .accessibilityLabel("Current file progress")
                    }
                    Text(progressDetail(progress)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else if let preview = model.preview {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(preview.files.count) matching · \(displayBytes(preview.estimatedBytes))\(preview.missingSizes > 0 ? "+" : "")")
                        .font(.callout.weight(.medium)).accessibilityIdentifier("importPreview")
                    if preview.duplicates.count + preview.undated > 0 {
                        Text("\(preview.duplicates.count) known duplicates · \(preview.undated) without a capture date")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !model.note.isEmpty {
                Text(model.note).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(4).textSelection(.enabled)
            }

            HStack {
                if model.activeImport {
                    Button("Cancel Import", role: .cancel, action: model.cancelImport)
                } else {
                    Button("Download") { model.download() }
                        .buttonStyle(.borderedProminent).disabled(!model.canDownload)
                    if !model.retryFiles.isEmpty && model.phase == .connected {
                        Button("Retry") { model.download(retry: true) }
                    }
                    if model.camera != nil {
                        Button("Rescan", action: model.connect).disabled(model.phase != .connected)
                    }
                }
                Spacer()
                if model.preferences.automatic { Image(systemName: "bolt.circle").help("Automatic import enabled") }
            }
            Divider()
            HStack {
                Button("Settings…") { show("settings") }
                Button("Import History…") { show("history") }
                Spacer()
                Button("Quit", action: model.quit).keyboardShortcut("q")
            }
            .buttonStyle(.borderless)
        }
        .padding(15)
        .frame(width: 375)
    }

    private var instructions: String {
        switch model.preferences.mode {
        case .wifi: "On the X-T30, open Playback → Wireless Communication. Join the camera’s Wi-Fi in macOS, then connect."
        case .autoSave: "Join the same Wi-Fi network. Register this Mac in the camera’s PC Auto Save settings, then start PC Auto Save from Playback."
        case .simulated: "Demo files exercise the import workflow. They are safe to discard."
        }
    }

    private func show(_ window: String) {
        openWindow(id: window)
        NSApp.activate()
    }

    private func progressDetail(_ progress: ImportProgress) -> String {
        var parts = [displayBytes(progress.fileBytes)]
        if progress.bytesPerSecond > 0 { parts.append(displayBytes(Int64(progress.bytesPerSecond)) + "/s") }
        if let eta = progress.remainingSeconds, eta.isFinite, eta < 86_400 {
            parts.append(Duration.seconds(Int(max(1, eta))).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2)))
        }
        return parts.joined(separator: " · ")
    }
}

struct FilterFields: View {
    @Binding var filters: Filters
    var expanded: Bool

    var body: some View {
        Picker("Date", selection: $filters.date) {
            ForEach(DatePreset.allCases) { Text($0.rawValue).tag($0) }
        }
        if filters.date == .custom {
            DatePicker("From", selection: $filters.from, displayedComponents: .date)
            DatePicker("Through", selection: $filters.through, displayedComponents: .date)
        }
        HStack(spacing: 12) {
            ForEach(MediaKind.allCases) { kind in
                Toggle(kind.rawValue, isOn: Binding(get: { filters.kinds.contains(kind) }, set: {
                    if $0 { filters.kinds.insert(kind) } else { filters.kinds.remove(kind) }
                }))
            }
        }
        Toggle("Skip previously imported files", isOn: $filters.skipImported)
        if expanded {
            Picker("Protection", selection: $filters.protection) {
                ForEach(Protection.allCases) { Text($0.rawValue).tag($0) }
            }
            TextField("Filename pattern", text: $filters.filenamePattern, prompt: Text("DSCF????.*"))
            TextField("Minimum bytes", value: $filters.minimumBytes, format: .number)
            TextField("Maximum bytes", value: $filters.maximumBytes, format: .number)
        }
    }
}

struct SettingsPanel: View {
    @Bindable var model: AppModel
    @State private var presetName = ""
    @State private var bluetooth = BluetoothScout()
    @State private var selectedPreset: UUID?
    @FocusState private var focusAddress: Bool

    var body: some View {
        TabView {
            general.tabItem { Label("General", systemImage: "gearshape") }
            camera.tabItem { Label("Camera", systemImage: "camera") }
            imports.tabItem { Label("Import", systemImage: "tray.and.arrow.down") }
            diagnostics.tabItem { Label("Diagnostics", systemImage: "waveform.path.ecg") }
        }
        .padding(12)
        .frame(width: 575, height: 535)
        .onAppear { NSApp.activate() }
    }

    private var general: some View {
        Form {
            Section {
                Toggle("Launch at login", isOn: Binding(get: {
                    model.loginStatus == .enabled || model.loginStatus == .requiresApproval
                }, set: model.setLogin))
                if model.loginStatus == .requiresApproval {
                    Button("Open Login Items", action: SMAppService.openSystemSettingsLoginItems)
                }
                Toggle("Automatic import", isOn: Binding(get: { model.preferences.automatic }, set: model.setAutomatic))
                Toggle("Notifications", isOn: Binding(get: { model.preferences.notifications }, set: model.setNotifications))
                Picker("Automatic import preset", selection: $model.preferences.defaultPreset) {
                    Text("Current filters").tag(nil as UUID?)
                    ForEach(model.preferences.presets) { Text($0.name).tag(Optional($0.id)) }
                }
            }
            Section("Saved Filter Presets") {
                HStack {
                    TextField("Preset name", text: $presetName)
                    Button("Save Current Filters") {
                        model.savePreset(presetName)
                        presetName = ""
                    }.disabled(presetName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                HStack {
                    Picker("Preset", selection: $selectedPreset) {
                        Text("Choose a preset").tag(nil as UUID?)
                        ForEach(model.preferences.presets) { Text($0.name).tag(Optional($0.id)) }
                    }
                    Button("Apply") { if let selectedPreset { model.applyPreset(selectedPreset) } }.disabled(selectedPreset == nil || model.activeImport)
                    Button("Remove") {
                        if let selectedPreset { model.removePreset(selectedPreset) }
                        selectedPreset = nil
                    }.disabled(selectedPreset == nil)
                }
            }
        }.formStyle(.grouped)
    }

    private var camera: some View {
        Form {
            Section {
                Picker("Connection", selection: Binding(get: { model.preferences.mode }, set: model.changeMode)) {
                    ForEach(model.availableModes) { Text($0.title).tag($0) }
                }.disabled(model.activeImport)
                if model.preferences.mode == .wifi {
                    TextField("Manual IPv4 address", text: $model.preferences.address, prompt: Text(LibFujiProvider.defaultAddress))
                        .focused($focusAddress)
                }
                Picker("Camera timezone", selection: $model.preferences.timezoneIdentifier) {
                    Text("Mac local timezone").tag("")
                    ForEach(TimeZone.knownTimeZoneIdentifiers, id: \.self) { Text($0).tag($0) }
                }
                .onChange(of: model.preferences.timezoneIdentifier) { _, _ in model.connect() }
                HStack {
                    Button("Connect / Rescan", action: model.connect)
                    Button("Disconnect", action: model.disconnect)
                    if model.availableModes.contains(.autoSave) {
                        Button("Register for PC AutoSave", action: model.pair)
                    }
                }.disabled(model.activeImport)
            }
            Section("Registered Cameras") {
                if model.preferences.cameras.isEmpty { Text("No cameras registered").foregroundStyle(.secondary) }
                ForEach(model.preferences.cameras, id: \.self) { item in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(item.name)
                            Text(item.model + " · " + item.mode.title).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Forget") { model.forget(item) }.disabled(model.activeImport)
                    }
                }
            }
            Section("Bluetooth Discovery") {
                Button("Look for Nearby Fujifilm Cameras", action: bluetooth.scan)
                Text(bluetooth.message).font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var imports: some View {
        Form {
            Section("Destination") {
                LabeledContent("Folder") {
                    HStack {
                        Text(model.preferences.destination).lineLimit(1).truncationMode(.middle).help(model.preferences.destination)
                        Button("Choose…", action: model.chooseFolder)
                    }
                }
                Picker("Organization", selection: $model.preferences.folderStructure) {
                    ForEach(FolderStructure.allCases) { Text($0.rawValue).tag($0) }
                }
                if model.preferences.folderStructure == .custom {
                    TextField("Date pattern", text: $model.preferences.folderPattern, prompt: Text("yyyy/MM/dd"))
                }
                Stepper("Reconnect attempts per file: \(model.preferences.retryLimit)", value: $model.preferences.retryLimit, in: 0...5)
            }
            Section("Filters") {
                FilterFields(filters: $model.preferences.filters, expanded: true)
                    .onChange(of: model.preferences.filters) { _, _ in model.filtersChanged() }
            }
        }.formStyle(.grouped)
            .disabled(model.activeImport)
    }

    private var diagnostics: some View {
        Form {
            Section {
                LabeledContent("Connection", value: model.phase.rawValue)
                Text(model.camera?.capabilities ?? "Connect a camera to see the capabilities of its transfer session.")
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Test Camera Connection", action: model.connect).disabled(model.activeImport)
                    Button("Export Report…", action: model.exportDiagnostics)
                }
                if !model.note.isEmpty { Text(model.note).font(.callout).textSelection(.enabled) }
            }
            Section("Connection Log") {
                ScrollView {
                    Text(model.logs.joined(separator: "\n"))
                        .font(.system(.caption, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }.frame(minHeight: 150)
            }
        }.formStyle(.grouped)
    }
}

struct HistoryPanel: View {
    let model: AppModel
    @State private var selected: String?
    @State private var records: [HistoryRecord] = []

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Import Sessions").font(.headline)
                    Spacer()
                    Button { Task { await model.loadSessions() } } label: { Image(systemName: "arrow.clockwise") }
                        .help("Refresh history")
                }.padding(9)
                List(model.sessions, selection: $selected) { session in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(session.camera).fontWeight(.medium)
                        Text(session.started.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                        Text("\(session.imported) imported · \(session.duplicates) skipped · \(session.failed) failed")
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 3).tag(session.id)
                }
            }.frame(minWidth: 250, idealWidth: 270)
            if let selected, let session = model.sessions.first(where: { $0.id == selected }) {
                VStack(alignment: .leading) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text(session.automatic ? "Automatic import" : "Manual import").font(.headline)
                            Text(displayBytes(session.bytes) + " transferred").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Open Folder") { NSWorkspace.shared.open(URL(fileURLWithPath: session.destination)) }
                    }.padding([.top, .horizontal], 10)
                    List(records) { file in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(file.filename)
                                Text(file.detail ?? file.status.rawValue.capitalized)
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            if let path = file.path {
                                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                                    .buttonStyle(.borderless)
                            }
                        }
                    }
                }.frame(minWidth: 350)
            } else {
                ContentUnavailableView("No import selected", systemImage: "clock.arrow.circlepath",
                    description: Text(model.historyError ?? "Select an import session to see its photographs and destination."))
                .frame(minWidth: 350)
            }
        }.task { await model.loadSessions() }
            .task(id: selected) { records = if let selected { await model.loadRecords(selected) } else { [] } }
            .onAppear { NSApp.activate() }
    }
}

func displayBytes(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
