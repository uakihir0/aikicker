import Foundation

// MARK: - Validated, normalized configuration used by the engine

public struct ResolvedConfig: Sendable, Equatable {
    public var orgId: String
    public var devinBaseUrl: String
    public var llm: LLMSettings
    public var discord: DiscordSettings?
    public var targets: [Target]
    public var discover: [DiscoverRule]
}

public struct Target: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public var name: String
    /// De-duplicated repositories. Never empty for configured targets; for discovered ones,
    /// the repos of the session's PRs (maybe none yet).
    public var repos: [String]
    public var goal: GoalConfig
    public var devin: ResolvedDevinTarget
    public var policy: Policy
    public var enabled: Bool
    /// True when the target was created by a discover rule.
    public var discovered = false

    public init(name: String, repos: [String], goal: GoalConfig = GoalConfig(), devin: ResolvedDevinTarget,
                policy: Policy, enabled: Bool = true, discovered: Bool = false) {
        self.name = name
        self.repos = repos
        self.goal = goal
        self.devin = devin
        self.policy = policy
        self.enabled = enabled
        self.discovered = discovered
    }
}

public struct ResolvedDevinTarget: Sendable, Equatable {
    public var sessionId: String?
    public var tags: [String]
    public var prompt: String?
    public var playbookId: String?
    public var maxAcuLimit: Int?

    public init(sessionId: String? = nil, tags: [String] = [], prompt: String? = nil, playbookId: String? = nil, maxAcuLimit: Int? = nil) {
        self.sessionId = sessionId
        self.tags = tags
        self.prompt = prompt
        self.playbookId = playbookId
        self.maxAcuLimit = maxAcuLimit
    }
}

public struct DiscoverRule: Sendable, Equatable {
    public var titlePrefix: String?
    public var repos: [String]?
    public var policy: Policy

    public init(titlePrefix: String?, repos: [String]?, policy: Policy) {
        self.titlePrefix = titlePrefix
        self.repos = repos
        self.policy = policy
    }

    public var summary: String {
        [titlePrefix.map { "タイトルが「\($0)」で始まる" }, repos.map { "\($0.joined(separator: " / ")) のいずれか" }]
            .compactMap { $0 }.joined(separator: "・")
    }
}

public struct ConfigError: Error, LocalizedError, Sendable, Equatable {
    public var problems: [String]
    public init(_ problems: [String]) { self.problems = problems }
    public var errorDescription: String? { problems.joined(separator: "\n") }
}

private let repoPattern = try! NSRegularExpression(pattern: #"^[^/\s]+/[^/\s]+$"#)
private let namePattern = try! NSRegularExpression(pattern: #"^[A-Za-z0-9._-]+$"#)

func fullMatch(_ re: NSRegularExpression, _ s: String) -> Bool {
    re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
}

public func isValidRepo(_ s: String) -> Bool { fullMatch(repoPattern, s) }
public func isValidTargetName(_ s: String) -> Bool { fullMatch(namePattern, s) }

extension AikickerConfig {
    /// Every problem in the configuration (empty = valid).
    public func problems(orgIdFallback: String?) -> [String] {
        do {
            _ = try resolve(orgIdFallback: orgIdFallback)
            return []
        } catch let e as ConfigError {
            return e.problems
        } catch {
            return [error.localizedDescription]
        }
    }

    /// Validate and normalize, applying defaults. Throws a ConfigError listing every problem.
    public func resolve(orgIdFallback: String?) throws -> ResolvedConfig {
        var problems: [String] = []
        if version != 1 { problems.append("version は 1 にしてください") }
        let orgId = devin.orgId.nonEmpty ?? orgIdFallback.nonEmpty
        if orgId == nil { problems.append("Devin の Organization ID がありません（devin.orgId か DEVIN_ORG_ID を設定してください）") }
        if URL(string: devin.baseUrl)?.scheme == nil { problems.append("devin.baseUrl が URL ではありません") }
        if llm.provider != "opencode-go" { problems.append("llm.provider は opencode-go のみ対応しています") }
        if llm.model.nonEmpty == nil { problems.append("llm.model を設定してください") }
        if URL(string: llm.baseUrl)?.scheme == nil { problems.append("llm.baseUrl が URL ではありません") }
        if let d = notify.discord, d.channelId.nonEmpty == nil { problems.append("notify.discord.channelId を設定してください") }
        if targets.isEmpty && discover.isEmpty { problems.append("監視対象がありません（targets か discover を設定してください）") }

        problems += Self.policyProblems(defaults.policy, where: "defaults.policy")
        let base = Policy().applying(defaults.policy)

        var names = Set<String>()
        var resolvedTargets: [Target] = []
        for (i, t) in targets.enumerated() {
            let name = t.name.trimmingCharacters(in: .whitespaces)
            let label = name.isEmpty ? "targets[\(i)]" : "ターゲット \(name)"
            if name.isEmpty { problems.append("\(label): name を設定してください") }
            else if !isValidTargetName(name) { problems.append("\(label): name には英数字と . _ - だけを使ってください") }
            else if names.contains(name) { problems.append("ターゲット名が重複しています: \(name)") }
            names.insert(name)

            let repos = dedupeRepos(t.repos.compactMap(\.nonEmpty))
            if repos.isEmpty { problems.append("\(label): repos を設定してください") }
            for r in repos where !isValidRepo(r) { problems.append("\(label): \(r) は owner/repo の形式ではありません") }

            problems += Self.policyProblems(t.policy, where: "\(label) の policy")
            let policy = base.applying(t.policy)
            if policy.onSessionEnded == .create && t.goal.description.nonEmpty == nil && t.devin.prompt.nonEmpty == nil {
                problems.append("\(label): onSessionEnded: create には goal.description か devin.prompt が必要です")
            }
            problems += Self.checkProblems(t.goal.checks, repos: repos, where: label)

            let tags = (t.devin.tags ?? []).compactMap(\.nonEmpty)
            resolvedTargets.append(Target(
                name: name,
                repos: repos,
                goal: GoalConfig(description: t.goal.description.nonEmpty, checks: t.goal.checks),
                devin: ResolvedDevinTarget(
                    sessionId: t.devin.sessionId.nonEmpty,
                    tags: tags.isEmpty ? ["aikicker:\(name)"] : tags,
                    prompt: t.devin.prompt.nonEmpty,
                    playbookId: t.devin.playbookId.nonEmpty,
                    maxAcuLimit: t.devin.maxAcuLimit
                ),
                policy: policy,
                enabled: t.enabled
            ))
        }

        var rules: [DiscoverRule] = []
        for (i, r) in discover.enumerated() {
            let label = "discover[\(i)]"
            let prefix = r.titlePrefix.flatMap { $0.isEmpty ? nil : $0 }
            let repos = r.repos.map { $0.compactMap(\.nonEmpty) }.flatMap { $0.isEmpty ? nil : dedupeRepos($0) }
            if prefix == nil && repos == nil { problems.append("\(label): titlePrefix か repos を設定してください") }
            for repo in repos ?? [] where !isValidRepo(repo) { problems.append("\(label): \(repo) は owner/repo の形式ではありません") }
            problems += Self.policyProblems(r.policy, where: "\(label) の policy")
            let policy = base.applying(r.policy)
            if policy.onSessionEnded == .create {
                problems.append("\(label): 自動検出したセッションでは onSessionEnded: create は使えません")
            }
            rules.append(DiscoverRule(titlePrefix: prefix, repos: repos, policy: policy))
        }

        if !problems.isEmpty { throw ConfigError(problems) }
        return ResolvedConfig(
            orgId: orgId!,
            devinBaseUrl: devin.baseUrl,
            llm: llm,
            discord: notify.discord,
            targets: resolvedTargets,
            discover: rules
        )
    }

    static func policyProblems(_ p: PolicyOverride, where label: String) -> [String] {
        var out: [String] = []
        if let v = p.maxKicks, v < 0 { out.append("\(label): maxKicks は 0 以上にしてください") }
        if let v = p.kickCooldownMinutes, v < 0 { out.append("\(label): kickCooldownMinutes は 0 以上にしてください") }
        if let v = p.stallMinutes, v <= 0 { out.append("\(label): stallMinutes は正の数にしてください") }
        if let v = p.maxSessions, v < 0 { out.append("\(label): maxSessions は 0 以上にしてください") }
        return out
    }

    /// Every repo referenced by a check must belong to the target; ambiguous checks are rejected.
    static func checkProblems(_ checks: [Check], repos: [String], where label: String) -> [String] {
        var out: [String] = []
        let known = Set(repos.map { $0.lowercased() })
        for (i, c) in checks.enumerated() {
            let at = "\(label), goal.checks[\(i)] (\(c.type.rawValue))"
            switch c.type {
            case .command:
                if c.run.nonEmpty == nil { out.append("\(at): run を設定してください") }
                if c.timeoutSeconds <= 0 { out.append("\(at): timeoutSeconds は正の数にしてください") }
                continue
            case .llm:
                continue
            case .session:
                if c.recentMessages <= 0 { out.append("\(at): recentMessages は正の数にしてください") }
                continue
            case .pr, .ci, .file:
                break
            }
            if let n = c.number, n <= 0 { out.append("\(at): number は正の数にしてください") }
            if let r = c.repo.nonEmpty {
                if !known.contains(r.lowercased()) { out.append("\(at): \(r) はターゲットの repos（\(repos.joined(separator: ", "))）にありません") }
            } else if repos.count > 1 {
                if c.type == .file { out.append("\(at): ターゲットに複数のリポジトリがあるので repo を指定してください") }
                if c.number != nil { out.append("\(at): number を使うときは repo も指定してください") }
            }
            if c.type == .file {
                if c.path.nonEmpty == nil { out.append("\(at): path を設定してください") }
                if let m = c.matches.nonEmpty, (try? NSRegularExpression(pattern: m)) == nil {
                    out.append("\(at): matches が正しい正規表現ではありません")
                }
            }
        }
        return out
    }
}

/// Case-insensitive de-duplication that keeps the first spelling.
func dedupeRepos(_ repos: [String]) -> [String] {
    var seen = Set<String>()
    return repos.filter { seen.insert($0.lowercased()).inserted }
}
