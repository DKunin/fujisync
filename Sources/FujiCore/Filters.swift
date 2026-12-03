import Foundation
import ImageIO

public enum DatePreset: String, CaseIterable, Codable, Identifiable, Sendable {
    case today = "Today", yesterday = "Yesterday", threeDays = "Last 3 days"
    case sevenDays = "Last 7 days", thirtyDays = "Last 30 days", custom = "Custom date range"
    case sinceImport = "Since last successful import", unimported = "All previously unimported"
    case all = "All photographs"
    public var id: Self { self }
}

public enum Protection: String, CaseIterable, Codable, Identifiable, Sendable {
    case any = "Any protection status", protected = "Protected only", unprotected = "Unprotected only"
    public var id: Self { self }
}

public struct Filters: Codable, Equatable, Sendable {
    public var date: DatePreset = .today
    public var from = Date()
    public var through = Date()
    public var kinds: Set<MediaKind> = [.jpeg, .raw]
    public var protection: Protection = .any
    public var minimumBytes: Int64?
    public var maximumBytes: Int64?
    public var filenamePattern = ""
    public var skipImported = true

    public init() {}

    public var skipsDuplicates: Bool { skipImported || date == .unimported }

    public func matches(_ file: CameraFile, now: Date, lastImport: Date?, calendar: Calendar) -> Bool {
        guard kinds.contains(file.kind) else { return false }
        if protection == .protected, file.protected != true { return false }
        if protection == .unprotected, file.protected != false { return false }
        if let minimumBytes, (file.bytes ?? -1) < minimumBytes { return false }
        if let maximumBytes, (file.bytes ?? .max) > maximumBytes { return false }
        if !filenamePattern.isEmpty, !Self.glob(filenamePattern, matches: file.filename) { return false }
        return matchesDate(file.captureDate, now: now, lastImport: lastImport, calendar: calendar)
    }

    public func matchesDate(_ capture: Date?, now: Date, lastImport: Date?, calendar: Calendar) -> Bool {
        if date == .all || date == .unimported { return true }
        guard let capture else { return false }
        if date == .sinceImport { return capture <= now && (lastImport.map { capture >= $0 } ?? true) }
        let today = calendar.startOfDay(for: now)
        let first: Date?
        let end: Date?
        switch date {
        case .custom:
            guard calendar.startOfDay(for: from) <= calendar.startOfDay(for: through) else { return false }
            first = calendar.startOfDay(for: from)
            end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: through))
        case .yesterday:
            first = calendar.date(byAdding: .day, value: -1, to: today)
            end = today
        default:
            let days = switch date { case .threeDays: 3; case .sevenDays: 7; case .thirtyDays: 30; default: 1 }
            first = calendar.date(byAdding: .day, value: 1 - days, to: today)
            end = calendar.date(byAdding: .day, value: 1, to: today)
        }
        guard let first, let end else { return false }
        return capture >= first && capture < end
    }

    private static func glob(_ pattern: String, matches filename: String) -> Bool {
        let expression = pattern.map { char in
            switch char {
            case "*": ".*"
            case "?": "."
            default: NSRegularExpression.escapedPattern(for: String(char))
            }
        }.joined()
        return filename.range(of: "\\A" + expression + "\\z", options: [.regularExpression, .caseInsensitive]) != nil
    }
}

public enum CaptureMetadata {
    public static func cameraDate(_ text: String, timezone: TimeZone) -> Date? {
        let groups = text.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let hasUTC = text.hasSuffix("Z")
        var main = String(groups.first ?? "")
        var hasOffset = false
        if let index = main.dropFirst(min(main.count, 15)).firstIndex(where: { $0 == "+" || $0 == "-" }) {
            let zone = main[index...].replacingOccurrences(of: ":", with: "")
            guard zone.count == 5 else { return nil }
            main = String(main[..<index]) + zone
            hasOffset = true
        } else if let suffix = groups.dropFirst().first, let index = suffix.firstIndex(where: { $0 == "+" || $0 == "-" }) {
            let zone = suffix[index...].replacingOccurrences(of: ":", with: "")
            guard zone.count == 5 else { return nil }
            main += zone
            hasOffset = true
        } else if hasUTC {
            if main.hasSuffix("Z") { main.removeLast() }
        }
        var result = parse(main, format: "yyyyMMdd'T'HHmmss" + (hasOffset ? "Z" : ""),
                           timezone: hasUTC ? TimeZone(secondsFromGMT: 0)! : timezone)
        if let suffix = groups.dropFirst().first {
            let digits = suffix.prefix(while: { $0.isASCII && $0.isNumber }).prefix(9)
            if let fraction = Double("0." + digits), !digits.isEmpty {
                result = result?.addingTimeInterval(fraction)
            }
        }
        return result
    }

    private static func parse(_ text: String, format: String, timezone: TimeZone) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = format
        formatter.timeZone = timezone
        formatter.isLenient = false
        guard let parsed = formatter.date(from: text) else { return nil }
        if !format.hasSuffix("Z"), formatter.string(from: parsed) != text { return nil }
        return parsed
    }

    public static func exifDate(at url: URL, timezone: TimeZone) -> Date? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
              let exif = properties[kCGImagePropertyExifDictionary as String] as? [String: Any],
              let value = exif[kCGImagePropertyExifDateTimeOriginal as String] as? String else { return nil }
        if let offset = exif["OffsetTimeOriginal"] as? String,
           let explicit = parse(value + offset, format: "yyyy:MM:dd HH:mm:ssXXXXX", timezone: timezone) {
            return explicit
        }
        return parse(value, format: "yyyy:MM:dd HH:mm:ss", timezone: timezone)
    }
}
