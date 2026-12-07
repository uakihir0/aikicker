import Foundation

// MARK: - Editable configuration

public let defaultLLMModel = "deepseek-v4.1-flash"
public let defaultLLMBaseURL = "https://opencode.ai/inference/go/openai/v1"
public let defaultDevinBaseURL = "https://api.devin.ai"

/// The whole configuration (stored as YAML). Unknown keys are ignored; missing keys take the defaults.
public struct AikickerConfig: Codable, Equatable, Sendable {
    public var version = 1
    public var devin = DevinSettings()
    public var llm = LLMSettings()
    public var notify = NotifySettings()
    public var defaults = Defaults()
    public var targets: [TargetConfig] = []
    public var discover: [DiscoverRuleConfig] = []

    public init() {}

    enum CodingKeys: String, CodingKey { case version, devin, llm, notify, defaults, targets, discover }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        devin = try c.decodeIfPresent(DevinSettings.self, forKey: .devin) ?? DevinSettings()
        llm = try c.decodeIfPresent(LLMSettings.self, forKey: .llm) ?? LLMSettings()
        notify = try c.decodeIfPresent(NotifySettings.self, forKey: .notify) ?? NotifySettings()
        defaults = try c.decodeIfPresent(Defaults.self, forKey: .defaults) ?? Defaults()
        targets = try c.decodeIfPresent([TargetConfig].self, forKey: .targets) ?? []
        discover = try c.decodeIfPresent([DiscoverRuleConfig].self, forKey: .discover) ?? []
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        if devin != DevinSettings() { try c.encode(devin, forKey: .devin) }
        try c.encode(llm, forKey: .llm)
        if notify.discord != nil { try c.encode(notify, forKey: .notify) }
        if !defaults.policy.isEmpty { try c.encode(defaults, forKey: .defaults) }
        if !targets.isEmpty { try c.encode(targets, forKey: .targets) }
        if !discover.isEmpty { try c.encode(discover, forKey: .discover) }
    }
}

public struct DevinSettings: Codable, Equatable, Sendable {
    /// Devin organization ID (`org-...`). Falls back to the `DEVIN_ORG_ID` secret.
    public var orgId: String?
    public var baseUrl: String = defaultDevinBaseURL

    public init(orgId: String? = nil, baseUrl: String = defaultDevinBaseURL) {
        self.orgId = orgId
        self.baseUrl = baseUrl
    }

    enum CodingKeys: String, CodingKey { case orgId, baseUrl }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        orgId = try c.decodeIfPresent(String.self, forKey: .orgId)
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? defaultDevinBaseURL
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(orgId.nonEmpty, forKey: .orgId)
        if baseUrl != defaultDevinBaseURL { try c.encode(baseUrl, forKey: .baseUrl) }
    }
}

public struct LLMSettings: Codable, Equatable, Sendable {
    public var provider = "opencode-go"
    public var model = defaultLLMModel
    public var baseUrl = defaultLLMBaseURL
    /// Sent as `reasoning_effort`; nil = model default.
    public var effort: String?
    /// Request JSON-schema structured output.
    public var jsonSchema = true

    public init() {}

    enum CodingKeys: String, CodingKey { case provider, model, baseUrl, effort, jsonSchema }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? "opencode-go"
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? defaultLLMModel
        baseUrl = try c.decodeIfPresent(String.self, forKey: .baseUrl) ?? defaultLLMBaseURL
        effort = try c.decodeIfPresent(String.self, forKey: .effort)
        jsonSchema = try c.decodeIfPresent(Bool.self, forKey: .jsonSchema) ?? true
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(provider, forKey: .provider)
        try c.encode(model, forKey: .model)
        if baseUrl != defaultLLMBaseURL { try c.encode(baseUrl, forKey: .baseUrl) }
        try c.encodeIfPresent(effort.nonEmpty, forKey: .effort)
        if !jsonSchema { try c.encode(false, forKey: .jsonSchema) }
    }
}

public struct NotifySettings: Codable, Equatable, Sendable {
    public var discord: DiscordSettings?
    public init(discord: DiscordSettings? = nil) { self.discord = discord }
}

public struct DiscordSettings: Codable, Equatable, Sendable {
    /// Channel where escalations are posted (a thread is opened per escalation).
    public var channelId = ""
    /// Discord user IDs allowed to instruct Devin through thread replies. Empty = anyone.
    public var allowedUserIds: [String] = []
    /// Optional mention prefix for escalation posts, e.g. "<@&ROLE_ID>".
    public var mention: String?

    public init(channelId: String = "", allowedUserIds: [String] = [], mention: String? = nil) {
        self.channelId = channelId
        self.allowedUserIds = allowedUserIds
        self.mention = mention
    }

    enum CodingKeys: String, CodingKey { case channelId, allowedUserIds, mention }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        channelId = try c.decodeIfPresent(String.self, forKey: .channelId) ?? ""
        allowedUserIds = try c.decodeIfPresent([String].self, forKey: .allowedUserIds) ?? []
        mention = try c.decodeIfPresent(String.self, forKey: .mention)
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(channelId, forKey: .channelId)
        try c.encode(allowedUserIds, forKey: .allowedUserIds)
        try c.encodeIfPresent(mention.nonEmpty, forKey: .mention)
    }
}

public struct Defaults: Codable, Equatable, Sendable {
    public var policy = PolicyOverride()
    public init(policy: PolicyOverride = PolicyOverride()) { self.policy = policy }
    enum CodingKeys: String, CodingKey { case policy }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        policy = try c.decodeIfPresent(PolicyOverride.self, forKey: .policy) ?? PolicyOverride()
    }
}

public enum SessionEndedAction: String, Codable, CaseIterable, Sendable {
    case escalate, create
}

/// Policy fields without defaults, so partial overrides can be layered.
public struct PolicyOverride: Codable, Equatable, Sendable {
    /// Maximum number of kicks sent to a single session before escalating.
    public var maxKicks: Int?
    /// Minimum minutes between two kicks to the same session.
    public var kickCooldownMinutes: Double?
    /// A "working" session with no activity for this long is considered stalled.
    public var stallMinutes: Double?
    /// What to do when the session has ended but the goal is not met.
    public var onSessionEnded: SessionEndedAction?
    /// Upper bound on sessions aikicker creates for one target.
    public var maxSessions: Int?
    /// Never let the session rest.
    public var keepAlive: Bool?

    public init(maxKicks: Int? = nil, kickCooldownMinutes: Double? = nil, stallMinutes: Double? = nil,
                onSessionEnded: SessionEndedAction? = nil, maxSessions: Int? = nil, keepAlive: Bool? = nil) {
        self.maxKicks = maxKicks
        self.kickCooldownMinutes = kickCooldownMinutes
        self.stallMinutes = stallMinutes
        self.onSessionEnded = onSessionEnded
        self.maxSessions = maxSessions
        self.keepAlive = keepAlive
    }

    public var isEmpty: Bool { self == PolicyOverride() }
}

/// Fully resolved policy.
public struct Policy: Equatable, Sendable, Codable {
    public var maxKicks = 5
    public var kickCooldownMinutes: Double = 30
    public var stallMinutes: Double = 60
    public var onSessionEnded: SessionEndedAction = .escalate
    public var maxSessions = 3
    public var keepAlive = false

    public init() {}

    public func applying(_ o: PolicyOverride) -> Policy {
        var p = self
        if let v = o.maxKicks { p.maxKicks = v }
        if let v = o.kickCooldownMinutes { p.kickCooldownMinutes = v }
        if let v = o.stallMinutes { p.stallMinutes = v }
        if let v = o.onSessionEnded { p.onSessionEnded = v }
        if let v = o.maxSessions { p.maxSessions = v }
        if let v = o.keepAlive { p.keepAlive = v }
        return p
    }
}

public struct TargetConfig: Codable, Equatable, Sendable, Identifiable {
    /// Editor identity only (not stored).
    public var id = UUID()
    public var name = ""
    /// Repositories in `owner/repo` form (`repo:` and `repos:` in YAML are merged).
    public var repos: [String] = []
    public var goal = GoalConfig()
    public var devin = DevinTargetConfig()
    public var policy = PolicyOverride()
    /// Set to false to skip this target without removing it.
    public var enabled = true

    public init(name: String = "", repos: [String] = [], goal: GoalConfig = GoalConfig(),
                devin: DevinTargetConfig = DevinTargetConfig(), policy: PolicyOverride = PolicyOverride(), enabled: Bool = true) {
        self.name = name
        self.repos = repos
        self.goal = goal
        self.devin = devin
        self.policy = policy
        self.enabled = enabled
    }

    public static func == (a: TargetConfig, b: TargetConfig) -> Bool {
        a.name == b.name && a.repos == b.repos && a.goal == b.goal && a.devin == b.devin && a.policy == b.policy && a.enabled == b.enabled
    }

    enum CodingKeys: String, CodingKey { case name, repo, repos, goal, devin, policy, enabled }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? ""
        let one = try c.decodeIfPresent(String.self, forKey: .repo)
        let many = try c.decodeIfPresent([String].self, forKey: .repos) ?? []
        repos = (one.map { [$0] } ?? []) + many
        goal = try c.decodeIfPresent(GoalConfig.self, forKey: .goal) ?? GoalConfig()
        devin = try c.decodeIfPresent(DevinTargetConfig.self, forKey: .devin) ?? DevinTargetConfig()
        policy = try c.decodeIfPresent(PolicyOverride.self, forKey: .policy) ?? PolicyOverride()
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(name, forKey: .name)
        if repos.count == 1 { try c.encode(repos[0], forKey: .repo) } else { try c.encode(repos, forKey: .repos) }
        if goal != GoalConfig() { try c.encode(goal, forKey: .goal) }
        if devin != DevinTargetConfig() { try c.encode(devin, forKey: .devin) }
        if !policy.isEmpty { try c.encode(policy, forKey: .policy) }
        if !enabled { try c.encode(false, forKey: .enabled) }
    }
}

public struct GoalConfig: Codable, Equatable, Sendable, Hashable {
    /// What "done" means. Optional: the session's own instructions define the task by default.
    public var description: String?
    /// Defaults to a single `session` check.
    public var checks: [Check] = []

    public init(description: String? = nil, checks: [Check] = []) {
        self.description = description
        self.checks = checks
    }

    enum CodingKeys: String, CodingKey { case description, checks }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        description = try c.decodeIfPresent(String.self, forKey: .description)
        checks = try c.decodeIfPresent([Check].self, forKey: .checks) ?? []
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(description.nonEmpty, forKey: .description)
        if !checks.isEmpty { try c.encode(checks, forKey: .checks) }
    }
}

public enum CheckType: String, Codable, CaseIterable, Sendable, Hashable {
    case pr, ci, file, command, llm, session
}

public enum PRState: String, Codable, CaseIterable, Sendable, Hashable {
    case open, merged
}

/// A goal check. One flat struct (fields used depend on `type`) so it is easy to edit in forms.
public struct Check: Codable, Equatable, Sendable, Hashable, Identifiable {
    public var id = UUID()
    public var type: CheckType
    /// pr / ci / file: repository the check applies to.
    public var repo: String?
    /// pr: required state (default merged).
    public var state: PRState = .merged
    /// pr / ci: explicit PR number.
    public var number: Int?
    /// ci: check-run names that must be green (empty = all).
    public var required: [String] = []
    /// file
    public var path = ""
    public var ref: String?
    public var contains: String?
    public var matches: String?
    public var exists = true
    /// command
    public var run = ""
    public var cwd: String?
    public var timeoutSeconds = 300
    /// llm / session
    public var criterion: String?
    /// session: number of most recent messages given to the LLM.
    public var recentMessages = 30

    public init(type: CheckType) { self.type = type }

    public static func == (a: Check, b: Check) -> Bool { a.normalized == b.normalized }
    public func hash(into hasher: inout Hasher) { hasher.combine(normalized) }

    /// The fields relevant for `type`, as written to YAML.
    var normalized: [String: String] {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(self),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [:] }
        return obj.mapValues { "\($0)" }
    }

    enum CodingKeys: String, CodingKey {
        case type, repo, state, number, required, path, ref, contains, matches, exists, run, cwd, timeoutSeconds, criterion, recentMessages
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        type = try c.decode(CheckType.self, forKey: .type)
        repo = try c.decodeIfPresent(String.self, forKey: .repo)
        state = try c.decodeIfPresent(PRState.self, forKey: .state) ?? .merged
        number = try c.decodeIfPresent(Int.self, forKey: .number)
        required = try c.decodeIfPresent([String].self, forKey: .required) ?? []
        path = try c.decodeIfPresent(String.self, forKey: .path) ?? ""
        ref = try c.decodeIfPresent(String.self, forKey: .ref)
        contains = try c.decodeIfPresent(String.self, forKey: .contains)
        matches = try c.decodeIfPresent(String.self, forKey: .matches)
        exists = try c.decodeIfPresent(Bool.self, forKey: .exists) ?? true
        run = try c.decodeIfPresent(String.self, forKey: .run) ?? ""
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        timeoutSeconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? 300
        criterion = try c.decodeIfPresent(String.self, forKey: .criterion)
        recentMessages = try c.decodeIfPresent(Int.self, forKey: .recentMessages) ?? 30
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(type, forKey: .type)
        switch type {
        case .pr:
            try c.encodeIfPresent(repo.nonEmpty, forKey: .repo)
            try c.encode(state, forKey: .state)
            try c.encodeIfPresent(number, forKey: .number)
        case .ci:
            try c.encodeIfPresent(repo.nonEmpty, forKey: .repo)
            try c.encodeIfPresent(number, forKey: .number)
            if !required.isEmpty { try c.encode(required, forKey: .required) }
        case .file:
            try c.encodeIfPresent(repo.nonEmpty, forKey: .repo)
            try c.encode(path, forKey: .path)
            try c.encodeIfPresent(ref.nonEmpty, forKey: .ref)
            try c.encodeIfPresent(contains.nonEmpty, forKey: .contains)
            try c.encodeIfPresent(matches.nonEmpty, forKey: .matches)
            if !exists { try c.encode(false, forKey: .exists) }
        case .command:
            try c.encode(run, forKey: .run)
            try c.encodeIfPresent(cwd.nonEmpty, forKey: .cwd)
            if timeoutSeconds != 300 { try c.encode(timeoutSeconds, forKey: .timeoutSeconds) }
        case .llm:
            try c.encodeIfPresent(criterion.nonEmpty, forKey: .criterion)
        case .session:
            try c.encodeIfPresent(criterion.nonEmpty, forKey: .criterion)
            if recentMessages != 30 { try c.encode(recentMessages, forKey: .recentMessages) }
        }
    }
}

public struct DevinTargetConfig: Codable, Equatable, Sendable {
    /// Pin a specific session. If omitted, the newest session matching `tags` is used.
    public var sessionId: String?
    /// Tags used to discover the session. Defaults to [`aikicker:<target name>`].
    public var tags: [String]?
    /// Prompt used when aikicker has to create a session.
    public var prompt: String?
    public var playbookId: String?
    public var maxAcuLimit: Int?

    public init(sessionId: String? = nil, tags: [String]? = nil, prompt: String? = nil, playbookId: String? = nil, maxAcuLimit: Int? = nil) {
        self.sessionId = sessionId
        self.tags = tags
        self.prompt = prompt
        self.playbookId = playbookId
        self.maxAcuLimit = maxAcuLimit
    }

    enum CodingKeys: String, CodingKey { case sessionId, tags, prompt, playbookId, maxAcuLimit }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(sessionId.nonEmpty, forKey: .sessionId)
        if let tags, !tags.isEmpty { try c.encode(tags, forKey: .tags) }
        try c.encodeIfPresent(prompt.nonEmpty, forKey: .prompt)
        try c.encodeIfPresent(playbookId.nonEmpty, forKey: .playbookId)
        try c.encodeIfPresent(maxAcuLimit, forKey: .maxAcuLimit)
    }
}

/// Rule that turns every matching Devin session into a target on each tick.
public struct DiscoverRuleConfig: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID()
    /// The session title must start with this (case-sensitive), e.g. "[yolo]".
    public var titlePrefix: String?
    /// The session must have opened a PR in at least one of these repositories.
    public var repos: [String]?
    /// Policy for the discovered targets, layered over `defaults.policy`.
    public var policy = PolicyOverride()

    public init(titlePrefix: String? = nil, repos: [String]? = nil, policy: PolicyOverride = PolicyOverride()) {
        self.titlePrefix = titlePrefix
        self.repos = repos
        self.policy = policy
    }

    public static func == (a: DiscoverRuleConfig, b: DiscoverRuleConfig) -> Bool {
        a.titlePrefix == b.titlePrefix && a.repos == b.repos && a.policy == b.policy
    }

    enum CodingKeys: String, CodingKey { case titlePrefix, repos, policy }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        titlePrefix = try c.decodeIfPresent(String.self, forKey: .titlePrefix)
        repos = try c.decodeIfPresent([String].self, forKey: .repos)
        policy = try c.decodeIfPresent(PolicyOverride.self, forKey: .policy) ?? PolicyOverride()
    }
    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(titlePrefix.nonEmpty, forKey: .titlePrefix)
        if let repos, !repos.isEmpty { try c.encode(repos, forKey: .repos) }
        if !policy.isEmpty { try c.encode(policy, forKey: .policy) }
    }
}
