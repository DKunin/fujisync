import CFuji
import Darwin
import Foundation

private final class NativeContext: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var deadline: UInt64?
    private var operation: UUID?
    let log: CameraLog

    init(log: @escaping CameraLog) { self.log = log }
    func reset(seconds: UInt64?, operation: UUID) {
        lock.withLock {
            self.operation = operation
            cancelled = false
            deadline = seconds.map { DispatchTime.now().uptimeNanoseconds + $0 * 1_000_000_000 }
        }
    }
    func cancel(_ value: UUID) {
        lock.withLock { if operation == value { cancelled = true } }
    }
    func finish(_ value: UUID) {
        lock.withLock { if operation == value { operation = nil } }
    }
    var shouldStop: Bool {
        lock.withLock { cancelled || deadline.map { DispatchTime.now().uptimeNanoseconds >= $0 } == true }
    }
}

private final class OperationCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isCancelled: Bool { lock.withLock { value } }
    func cancel() { lock.withLock { value = true } }
}

private final class Collector {
    var files: [CameraFile] = []
    let timezone: TimeZone
    init(_ timezone: TimeZone) { self.timezone = timezone }

    func add(_ raw: FSObject) {
        let filename = readCString(raw.filename)
        guard let kind = MediaKind(filename: filename) else { return }
        let created = readCString(raw.created)
        let modified = readCString(raw.modified)
        let captureDate = CaptureMetadata.cameraDate(created, timezone: timezone)
        let date = captureDate ?? CaptureMetadata.cameraDate(modified, timezone: timezone)
        files.append(CameraFile(id: raw.handle, storage: raw.storage, filename: filename, kind: kind,
            bytes: raw.size == 0 || raw.size == UInt32.max ? nil : Int64(raw.size), captureDate: date,
            captureSource: captureDate != nil ? .cameraCapture : .cameraModified,
            protected: raw.protection <= 3 ? raw.protection != 0 : nil,
            cameraDateKey: captureDate != nil ? created : nil))
    }
}

private final class ProgressCallback {
    let report: ByteProgress
    let context: NativeContext
    init(_ report: @escaping ByteProgress, _ context: NativeContext) {
        self.report = report
        self.context = context
    }
}

private func readCString<T>(_ value: T) -> String {
    withUnsafeBytes(of: value) { bytes in
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

public final class LibFujiProvider: CameraProvider, @unchecked Sendable {
    private let queue = DispatchQueue(label: "FujiSync.libfuji", qos: .utility)
    private let context: NativeContext
    private let mode: ConnectionMode
    private let address: String
    private let client: String
    private let registrationUntil: Date?
    private var connection: OpaquePointer?
    private var pendingCamera: Camera?
    public static var defaultAddress: String { String(cString: fs_default_address()) }

    public init(mode: ConnectionMode, address: String = "", client: String, registrationUntil: Date? = nil, log: @escaping CameraLog = { _ in }) {
        self.mode = mode
        self.address = address
        self.client = String(client.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }.prefix(24))
        self.registrationUntil = registrationUntil
        self.context = NativeContext(log: log)
    }

    deinit { fs_destroy(connection) }

    private func work<T>(seconds: UInt64? = nil, _ operation: @escaping @Sendable () throws -> T) async throws -> T {
        let operationID = UUID()
        let cancelled = OperationCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    self.context.reset(seconds: seconds, operation: operationID)
                    defer { self.context.finish(operationID) }
                    do {
                        if cancelled.isCancelled { throw CancellationError() }
                        let result = try operation()
                        if cancelled.isCancelled { throw CancellationError() }
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: cancelled.isCancelled ? CancellationError() : error)
                    }
                }
            }
        } onCancel: {
            cancelled.cancel()
            self.context.cancel(operationID)
        }
    }

    private func fresh() throws -> OpaquePointer {
        fs_destroy(connection)
        connection = nil
        let box = Unmanaged.passUnretained(context).toOpaque()
        guard let pointer = fs_create(box, { raw, message in
            guard let raw, let message else { return }
            Unmanaged<NativeContext>.fromOpaque(raw).takeUnretainedValue().log(String(cString: message))
        }, { raw in
            guard let raw else { return true }
            return Unmanaged<NativeContext>.fromOpaque(raw).takeUnretainedValue().shouldStop
        }) else { throw CameraError.native("Create session", -100, 0) }
        connection = pointer
        return pointer
    }

    public func discover() async throws -> Discovery {
        try await work(seconds: 4) {
            switch self.mode {
            case .wifi:
                if self.address.isEmpty, !fs_camera_wifi_route() { return .waiting }
                let host = self.address.isEmpty ? Self.defaultAddress : self.address
                return .found(Camera(id: "endpoint:" + host, name: "Camera Wi-Fi", model: "Fujifilm", address: host, mode: .wifi))
            case .autoSave:
                let session = try self.fresh()
                var identity = FSIdentity()
                let accepting = self.registrationUntil.map { Date() < $0 } == true
                let result = fs_listen(session, self.client, accepting, &identity)
                if result == FS_TIMEOUT { return .waiting }
                guard result == 0 || result == FS_REGISTERED else {
                    throw CameraError.native("PC AutoSave discovery", result, 0)
                }
                let camera = self.camera(identity)
                self.pendingCamera = result == 0 ? camera : nil
                return result == FS_REGISTERED ? .registered(camera) : .found(camera)
            case .simulated:
                throw CameraError.unsupported("Use the simulated provider.")
            }
        }
    }

    public func connect(to camera: Camera) async throws -> Camera {
        try await work(seconds: 40) {
            let session: OpaquePointer
            if camera.mode == .autoSave {
                guard self.pendingCamera?.id == camera.id, let connection = self.connection else {
                    throw CameraError.unsupported("Start PC AutoSave on the camera to establish a LAN session.")
                }
                session = connection
                self.pendingCamera = nil
            } else {
                session = try self.fresh()
            }
            var identity = FSIdentity()
            identity.autosave = camera.mode == .autoSave
            Self.copy(camera.address, to: &identity.address)
            if identity.autosave {
                Self.copy(camera.name, to: &identity.name)
                Self.copy(camera.model, to: &identity.model)
            }
            let result = fs_connect(session, self.client, &identity)
            do { try self.check(result, session, "Open camera session") }
            catch { fs_destroy(self.connection); self.connection = nil; throw error }
            return self.camera(identity)
        }
    }

    public func heartbeat() async throws {
        try await work(seconds: 10) {
            guard let session = self.connection else { throw CameraError.disconnected }
            try self.check(fs_ping(session), session, "Read camera status")
        }
    }

    public func disconnect() async {
        await withCheckedContinuation { continuation in
            queue.async {
                fs_destroy(self.connection)
                self.connection = nil
                self.pendingCamera = nil
                continuation.resume()
            }
        }
    }

    public func files(timezone: TimeZone) async throws -> [CameraFile] {
        try await work {
            guard let session = self.connection else { throw CameraError.disconnected }
            let collector = Collector(timezone)
            let result = fs_list(session, { raw, object in
                guard let raw, let object else { return false }
                Unmanaged<Collector>.fromOpaque(raw).takeUnretainedValue().add(object.pointee)
                return true
            }, Unmanaged.passUnretained(collector).toOpaque())
            try self.check(result, session, "Enumerate camera objects")
            return collector.files
        }
    }

    public func download(_ file: CameraFile, to destination: URL, progress: @escaping ByteProgress) async throws {
        try await work {
            guard let session = self.connection else { throw CameraError.disconnected }
            let fd = open(destination.path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            defer { close(fd) }
            let callback = ProgressCallback(progress, self.context)
            let result = fs_download(session, file.id, fd, { raw, received in
                guard let raw else { return false }
                let callback = Unmanaged<ProgressCallback>.fromOpaque(raw).takeUnretainedValue()
                if callback.context.shouldStop { return false }
                callback.report(Int64(received))
                return true
            }, Unmanaged.passUnretained(callback).toOpaque())
            try self.check(result, session, "Download " + file.filename)
        }
    }

    private func check(_ result: Int32, _ native: OpaquePointer, _ action: String) throws {
        guard result != 0 else { return }
        if result == FS_CANCELLED { throw CancellationError() }
        if result == FS_CAMERA_SELECTED {
            throw CameraError.unsupported("Select image browsing or receiving all available images on the camera. Camera-selected push is unavailable.")
        }
        throw CameraError.native(action, result, fs_response(native))
    }

    private static func copy<T>(_ text: String, to value: inout T) {
        withUnsafeMutableBytes(of: &value) { output in
            for (index, byte) in text.utf8.prefix(max(0, output.count - 1)).enumerated() {
                output[index] = byte
            }
        }
    }

    private func camera(_ value: FSIdentity) -> Camera {
        let name = readCString(value.name)
        let model = readCString(value.model)
        let serial = readCString(value.serial)
        let address = readCString(value.address)
        let fallback = [model, name].filter { !$0.isEmpty }.joined(separator: ":")
        return Camera(id: serial.isEmpty ? "fuji-name:" + (fallback.isEmpty ? address : fallback) : "fuji-serial:" + serial,
            name: name.isEmpty ? "Fujifilm camera" : name,
            model: model.isEmpty ? "Unreported model" : model,
            address: address, mode: mode,
            capabilities: mode == .wifi
                ? "PTP session open. Selective browsing when the camera exposes objects. Camera Wi-Fi may expose JPEG and MOV only."
                : "PC AutoSave session open. FujiSync can filter the objects this session exposes, including RAF when available.")
    }
}

public actor SimulatedProvider: CameraProvider {
    public enum Fault: String, Sendable { case none, interruptOnce, fail }
    private var online = false
    private var fault: Fault
    private var remainingConnectionsToReject: Int
    public private(set) var connections = 0

    public init(fault: Fault = .none, remainingConnectionsToReject: Int = 0) {
        self.fault = fault
        self.remainingConnectionsToReject = remainingConnectionsToReject
    }

    public func discover() -> Discovery { .found(.simulated) }
    public func connect(to camera: Camera) throws -> Camera {
        connections += 1
        if remainingConnectionsToReject > 0 {
            remainingConnectionsToReject -= 1
            throw CameraError.disconnected
        }
        online = true
        return .simulated
    }
    public func disconnect() { online = false }
    public func heartbeat() throws { if !online { throw CameraError.disconnected } }

    public func files(timezone: TimeZone) throws -> [CameraFile] {
        try heartbeat()
        let now = Date()
        let today = max(Calendar.current.startOfDay(for: now), now.addingTimeInterval(-60))
        let yesterday = Calendar.current.date(byAdding: .day, value: -1, to: today)
        return [
            CameraFile(id: 1, filename: "DSCF0001.JPG", kind: .jpeg, bytes: 384_000, captureDate: today, protected: false),
            CameraFile(id: 2, filename: "DSCF0001.RAF", kind: .raw, bytes: 768_000, captureDate: today, protected: false),
            CameraFile(id: 3, filename: "DSCF0002.JPG", kind: .jpeg, bytes: 384_000, captureDate: yesterday, protected: true),
            CameraFile(id: 4, filename: "DSCF0003.MOV", kind: .video, bytes: 960_000, captureDate: today, protected: false),
            CameraFile(id: 5, filename: "DSCF0001-COPY.JPG", kind: .jpeg, bytes: 384_000, captureDate: today, protected: false),
            CameraFile(id: 6, filename: "DSCF0004.JPG", kind: .jpeg, bytes: 384_000, captureDate: nil, protected: nil)
        ].map { file in
            var file = file
            if let date = file.captureDate {
                file.cameraDateKey = file.id == 3 ? Calendar.current.startOfDay(for: date).description : Calendar.current.startOfDay(for: today).description
            }
            return file
        }
    }

    public func download(_ file: CameraFile, to destination: URL, progress: @escaping ByteProgress) async throws {
        try heartbeat()
        let stream = try FileHandle(forWritingTo: destination)
        defer { try? stream.close() }
        let size = Int(file.bytes ?? 0)
        let seed: UInt8 = file.id == 5 ? 1 : UInt8(truncatingIfNeeded: file.id)
        let header: Data = switch file.kind {
        case .jpeg: Data([0xff, 0xd8, 0xff])
        case .raw: Data("FUJIFILMCCD-RAW ".utf8)
        case .video: Data([0, 0, 0, 16] + Array("ftypqt  ".utf8))
        }
        let jpeg = file.kind == .jpeg ? try DemoJPEG.bytes(seed: seed, count: size) : nil
        for offset in stride(from: 0, to: size, by: 96_000) {
            try Task.checkCancellation()
            if offset > 0, fault == .interruptOnce {
                fault = .none
                online = false
                throw CameraError.transferInterrupted
            }
            if offset > 0, fault == .fail { throw CameraError.simulatedFailure }
            var chunk = Data(repeating: seed, count: min(96_000, size - offset))
            if let jpeg { chunk = jpeg.subdata(in: offset..<(offset + chunk.count)) }
            else if offset == 0 { chunk.replaceSubrange(0..<header.count, with: header) }
            try stream.write(contentsOf: chunk)
            progress(Int64(offset + chunk.count))
            try await Task.sleep(for: .milliseconds(50))
        }
    }
}
