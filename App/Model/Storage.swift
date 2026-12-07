import AikickerCore
import Foundation
import Security

/// Where the app keeps its files: ~/Library/Application Support/aikicker/
enum AppPaths {
    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("aikicker", isDirectory: true)
    }
    static var config: URL { directory.appendingPathComponent("config.yaml") }
    static var preferences: URL { directory.appendingPathComponent("preferences.json") }
    static var state: URL { directory.appendingPathComponent("state.json") }
    static var log: URL { directory.appendingPathComponent("activity.log") }

    static func ensureDirectory() {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
}

/// Secrets live in the login Keychain as one item (a JSON dictionary), so access is asked for at most once.
enum SecretsStore {
    private static let service = "aikicker"
    private static let account = "secrets"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func load() -> [String: String] {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess, let data = item as? Data,
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return dict
    }

    static func save(_ secrets: [String: String]) throws {
        let clean = secrets.filter { !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let data = try JSONEncoder().encode(clean)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrLabel as String] = "aikicker API keys"
            let s = SecItemAdd(add as CFDictionary, nil)
            if s != errSecSuccess { throw KeychainError(status: s) }
        } else if status != errSecSuccess {
            throw KeychainError(status: status)
        }
    }

    struct KeychainError: LocalizedError {
        let status: OSStatus
        var errorDescription: String? {
            "キーチェーンに保存できません: \(SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)")"
        }
    }
}

/// Appends activity lines to a file on a background queue.
final class LogFile: @unchecked Sendable {
    private let queue = DispatchQueue(label: "aikicker.log")
    private let url: URL
    init(url: URL) { self.url = url }

    func append(_ line: String) {
        queue.async { [url] in
            let data = Data((line + "\n").utf8)
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Keep the file from growing without bound (keeps the newest half when over 5 MB).
    func trimIfNeeded() {
        queue.async { [url] in
            guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 5_000_000,
                  let data = try? Data(contentsOf: url) else { return }
            try? data.suffix(size / 2).write(to: url, options: .atomic)
        }
    }
}
