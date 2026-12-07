import Foundation
import Yams

/// API keys and tokens, stored in the Keychain and included in exports.
public enum SecretKey: String, CaseIterable, Sendable, Identifiable {
    case devinApiKey = "DEVIN_API_KEY"
    case devinOrgId = "DEVIN_ORG_ID"
    case githubToken = "GITHUB_TOKEN"
    case opencodeApiKey = "OPENCODE_API_KEY"
    case discordBotToken = "DISCORD_BOT_TOKEN"

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .devinApiKey: "Devin API キー（cog_...）"
        case .devinOrgId: "Devin Organization ID"
        case .githubToken: "GitHub トークン"
        case .opencodeApiKey: "OpenCode Go API キー"
        case .discordBotToken: "Discord Bot トークン"
        }
    }

    public var help: String {
        switch self {
        case .devinApiKey: "必須。Devin の Service User のキー"
        case .devinOrgId: "設定の devin.orgId が空のときに使います"
        case .githubToken: "空なら GitHub CLI のトークン（gh auth token）を使います"
        case .opencodeApiKey: "session / llm チェックとトリアージに使います"
        case .discordBotToken: "Discord 通知を設定したときに必須"
        }
    }

    /// Not secret, shown in plain text.
    public var isPlain: Bool { self == .devinOrgId }
}

/// App-level preferences.
public struct AppPreferences: Codable, Equatable, Sendable {
    /// Minutes between ticks.
    public var intervalMinutes: Double = 15
    /// Evaluate and decide, but do not message Devin or Discord, and do not save state.
    public var dryRun = false
    /// Start watching when the app launches.
    public var watchOnLaunch = true
    /// Show macOS notifications for escalations and goal announcements.
    public var systemNotifications = true

    public init() {}

    enum CodingKeys: String, CodingKey { case intervalMinutes, dryRun, watchOnLaunch, systemNotifications }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        intervalMinutes = try c.decodeIfPresent(Double.self, forKey: .intervalMinutes) ?? 15
        dryRun = try c.decodeIfPresent(Bool.self, forKey: .dryRun) ?? false
        watchOnLaunch = try c.decodeIfPresent(Bool.self, forKey: .watchOnLaunch) ?? true
        systemNotifications = try c.decodeIfPresent(Bool.self, forKey: .systemNotifications) ?? true
    }
}

/// Everything that is moved by an export / import: settings, API keys, monitoring state and app preferences.
public struct SettingsBundle: Equatable, Sendable {
    public var config: AikickerConfig?
    public var secrets: [String: String]
    public var app: AppPreferences?
    /// Kick counts, escalations, cached LLM verdicts.
    public var state: EngineState?

    public init(config: AikickerConfig?, secrets: [String: String] = [:], app: AppPreferences? = nil, state: EngineState? = nil) {
        self.config = config
        self.secrets = secrets
        self.app = app
        self.state = state
    }
}

public struct SettingsIOError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

public enum SettingsIO {
    static let configKeys: Set<String> = ["version", "devin", "llm", "notify", "defaults", "targets", "discover"]

    /// YAML of the configuration alone (how the app stores it on disk).
    public static func configYAML(_ config: AikickerConfig) throws -> String {
        try YAMLEncoder().encode(config)
    }

    public static func decodeConfig(yaml: String) throws -> AikickerConfig {
        do {
            return try YAMLDecoder().decode(AikickerConfig.self, from: yaml)
        } catch {
            throw SettingsIOError(message: "設定を読み込めません: \(describeYAML(error))")
        }
    }

    /// One YAML file with everything: the configuration at the top level, then `secrets`, `app` and `state`.
    public static func exportYAML(_ bundle: SettingsBundle, exportedAt: Date = Date()) throws -> String {
        var text = """
        # aikicker export — \(exportedAt.isoString)
        # Contains the settings, API keys and tokens (`secrets`), app preferences (`app`) and
        # monitoring state (`state`). Keep this file private.

        """
        if let config = bundle.config { text += try configYAML(config) }
        let secrets = bundle.secrets.filter { !$0.value.isEmpty }
        if !secrets.isEmpty {
            text += "\n" + (try Yams.dump(object: ["secrets": secrets], sortKeys: true))
        }
        if let app = bundle.app {
            text += "\n" + (try YAMLEncoder().encode(["app": app]))
        }
        if let state = bundle.state, !state.targets.isEmpty {
            text += "\n" + (try YAMLEncoder().encode(["state": state]))
        }
        return text
    }

    /// Parse a file written by `exportYAML`.
    public static func parseImport(_ text: String) throws -> SettingsBundle {
        let loaded: Any?
        do {
            loaded = try Yams.load(yaml: text)
        } catch {
            throw SettingsIOError(message: "YAML として読み込めません: \(describeYAML(error))")
        }
        guard let dict = loaded as? [String: Any] else {
            throw SettingsIOError(message: "aikicker のエクスポートファイルではありません")
        }
        let hasConfig = !configKeys.isDisjoint(with: dict.keys)
        if !hasConfig && dict["secrets"] == nil && dict["app"] == nil && dict["state"] == nil {
            throw SettingsIOError(message: "aikicker のエクスポートファイルではありません（設定・API キー・状態のどれも含まれていません）")
        }
        let config = hasConfig ? try decodeConfig(yaml: text) : nil

        var secrets: [String: String] = [:]
        if let raw = dict["secrets"] {
            guard let map = raw as? [String: Any] else { throw SettingsIOError(message: "secrets はキーと値の対応にしてください") }
            for (k, v) in map { secrets[k] = "\(v)" }
        }
        struct Extras: Decodable {
            var app: AppPreferences?
            var state: EngineState?
        }
        let extras: Extras
        do {
            extras = try YAMLDecoder().decode(Extras.self, from: text)
        } catch {
            throw SettingsIOError(message: "アプリの設定か状態を読み込めません: \(describeYAML(error))")
        }
        return SettingsBundle(config: config, secrets: secrets, app: extras.app, state: extras.state)
    }
}

private func describeYAML(_ error: Error) -> String {
    if let e = error as? DecodingError { return describe(e) }
    return "\(error)"
}
