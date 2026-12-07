import CryptoKit
import Foundation

extension String {
    /// nil for empty / whitespace-only strings.
    public var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}

extension Optional where Wrapped == String {
    public var nonEmpty: String? { self?.nonEmpty }
}

/// Collapse whitespace and truncate with an ellipsis.
func oneLine(_ s: String, _ max: Int) -> String {
    let flat = s.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    return flat.count <= max ? flat : String(flat.prefix(max - 1)) + "…"
}

func truncate(_ s: String, _ max: Int) -> String {
    s.count <= max ? s : String(s.prefix(max - 1)) + "…"
}

func sha256Hex(_ data: Data, length: Int) -> String {
    let digest = SHA256.hash(data: data)
    return String(digest.map { String(format: "%02x", $0) }.joined().prefix(length))
}

/// Stable hash of an Encodable value (JSON with sorted keys).
func stableHash<T: Encodable>(_ value: T, length: Int) -> String {
    let enc = JSONEncoder()
    enc.outputFormatting = [.sortedKeys]
    let data = (try? enc.encode(value)) ?? Data()
    return sha256Hex(data, length: length)
}

/// ISO-8601 with milliseconds.
enum ISO {
    nonisolated(unsafe) private static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    nonisolated(unsafe) private static let plain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private static let lock = NSLock()

    static func string(_ date: Date) -> String {
        lock.withLock { withFraction.string(from: date) }
    }

    static func date(_ s: String) -> Date? {
        lock.withLock { withFraction.date(from: s) ?? plain.date(from: s) }
    }
}

extension Date {
    public var isoString: String { ISO.string(self) }
    public init?(iso: String) {
        guard let d = ISO.date(iso) else { return nil }
        self = d
    }
}
