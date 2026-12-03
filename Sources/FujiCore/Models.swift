import Foundation

public enum ConnectionMode: String, CaseIterable, Codable, Identifiable, Sendable {
    case wifi, autoSave, simulated
    public var id: Self { self }
    public var title: String {
        switch self {
        case .wifi: "Camera Wi-Fi"
        case .autoSave: "PC AutoSave (LAN)"
        case .simulated: "Simulated camera"
        }
    }
}

public struct Camera: Codable, Hashable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var model: String
    public var address: String
    public var mode: ConnectionMode
    public var capabilities: String

    public init(id: String, name: String, model: String, address: String, mode: ConnectionMode, capabilities: String = "") {
        self.id = id
        self.name = name
        self.model = model
        self.address = address
        self.mode = mode
        self.capabilities = capabilities
    }

    public static let simulated = Camera(id: "simulation:XT30", name: "FujiSync Demo",
        model: "X-T30 (simulated)", address: "", mode: .simulated,
        capabilities: "Simulated JPEG, RAF, MOV and protection metadata. Faults can be injected from the diagnostics CLI.")
}

public enum MediaKind: String, CaseIterable, Codable, Identifiable, Sendable {
    case jpeg = "JPEG", raw = "RAF", video = "Video"
    public var id: Self { self }
    public init?(filename: String) {
        switch (filename as NSString).pathExtension.lowercased() {
        case "jpg", "jpeg": self = .jpeg
        case "raf": self = .raw
        case "mov", "mp4", "m4v", "avi": self = .video
        default: return nil
        }
    }
}

public enum CaptureSource: String, Codable, Sendable { case exif, cameraCapture, cameraModified, unknown }

public struct CameraFile: Identifiable, Hashable, Sendable {
    public var id: UInt32
    public var storage: UInt32
    public var filename: String
    public var kind: MediaKind
    public var bytes: Int64?
    public var captureDate: Date?
    public var captureSource: CaptureSource
    public var protected: Bool?
    public var cameraDateKey: String?

    public init(id: UInt32, storage: UInt32 = 0, filename: String, kind: MediaKind,
                bytes: Int64?, captureDate: Date?, captureSource: CaptureSource = .cameraCapture,
                protected: Bool? = nil, cameraDateKey: String? = nil) {
        self.id = id
        self.storage = storage
        self.filename = filename
        self.kind = kind
        self.bytes = bytes
        self.captureDate = captureDate
        self.captureSource = captureDate == nil ? .unknown : captureSource
        self.protected = protected
        self.cameraDateKey = cameraDateKey
    }

    public var fingerprint: String? {
        guard let bytes, bytes > 0 else { return nil }
        let dateKey = cameraDateKey ?? captureDate.map { String($0.timeIntervalSince1970) }
        guard let dateKey, captureSource != .cameraModified else { return nil }
        return [String(storage), filename.precomposedStringWithCanonicalMapping.lowercased(),
                String(bytes), dateKey].map { "\($0.utf8.count):\($0)" }.joined()
    }

    public var retryKey: String? {
        guard let cameraDateKey = cameraDateKey ?? captureDate.map({ String($0.timeIntervalSince1970) })
        else { return nil }
        return "\(storage)/\(filename)/\(bytes ?? -1)/\(cameraDateKey)"
    }
}

public enum Discovery: Sendable {
    case waiting
    case found(Camera)
    case registered(Camera)
}

public typealias ByteProgress = @Sendable (Int64) -> Void
public typealias CameraLog = @Sendable (String) -> Void

public protocol CameraProvider: Sendable {
    func discover() async throws -> Discovery
    func connect(to camera: Camera) async throws -> Camera
    func disconnect() async
    func heartbeat() async throws
    func files(timezone: TimeZone) async throws -> [CameraFile]
    func download(_ file: CameraFile, to destination: URL, progress: @escaping ByteProgress) async throws
}

public enum CameraError: LocalizedError, Sendable {
    case disconnected
    case transferInterrupted
    case native(String, Int32, Int32)
    case unsupported(String)
    case unsafeFilename(String)
    case sizeMismatch(String, Int64, Int64)
    case invalidOriginal(String)
    case simulatedFailure
    case destinationUnavailable

    public var errorDescription: String? {
        switch self {
        case .disconnected: "The camera is disconnected."
        case .transferInterrupted: "The camera connection was interrupted."
        case let .native(action, code, response): "\(action) failed (libfuji \(code), PTP \(String(response, radix: 16)))."
        case let .unsupported(reason): reason
        case let .unsafeFilename(name): "The camera returned an invalid filename (\(name))."
        case let .sizeMismatch(name, expected, actual): "\(name) should be \(expected) bytes. Received \(actual)."
        case let .invalidOriginal(name): "\(name) does not contain a valid original file header."
        case .simulatedFailure: "The simulated camera rejected this transfer."
        case .destinationUnavailable: "The destination is unavailable. Reconnect the drive or select another folder."
        }
    }

    public var connectionLost: Bool {
        switch self {
        case .disconnected, .transferInterrupted: true
        case let .native(_, code, _): [-1, -3, -5, -9, -10, -11].contains(code)
        default: false
        }
    }
}
