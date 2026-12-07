import Foundation

/// Persistent state between ticks.
public struct EngineState: Codable, Equatable, Sendable {
    public var version = 1
    public var targets: [String: TargetState] = [:]
    public init() {}

    enum CodingKeys: String, CodingKey { case version, targets }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        targets = try c.decodeIfPresent([String: TargetState].self, forKey: .targets) ?? [:]
    }

    public static func load(from url: URL) throws -> EngineState {
        guard FileManager.default.fileExists(atPath: url.path) else { return EngineState() }
        return try JSONDecoder().decode(EngineState.self, from: Data(contentsOf: url))
    }

    /// Atomically write the state file.
    public func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try enc.encode(self).write(to: url, options: .atomic)
    }
}

public struct Escalation: Codable, Equatable, Sendable {
    /// Why we escalated (shown to humans and used for de-duplication).
    public var reason: String
    /// Session the escalation is about.
    public var sessionId: String?
    public var openedAt: String
    /// Discord thread opened for this escalation, when Discord is configured.
    public var discordThreadId: String?
    /// Newest Discord message already processed in the thread.
    public var discordLastSeenId: String?
    /// Session status snapshot when escalated; a change closes the escalation.
    public var sessionStatusKey: String?
}

public enum DoneBy: String, Codable, Sendable {
    /// Re-armed by new session activity.
    case goal
    /// Sticky (`!done` or marked done in the app).
    case human
}

public struct TargetState: Codable, Equatable, Sendable {
    public var sessionId: String?
    /// Kicks sent to `sessionId`. Reset when the session changes.
    public var kicks = 0
    public var lastKickAt: String?
    /// Fingerprint of the session's PRs when we last kicked; a change counts as progress.
    public var prSignatureAtKick: String?
    /// Sessions created by aikicker for this target.
    public var sessionsCreated = 0
    public var escalation: Escalation?
    /// Paused by a human: no kicks or escalations.
    public var paused = false
    /// Marked done by a human or because the goal was met.
    public var doneAt: String?
    public var doneBy: DoneBy?
    /// Fingerprint of the target definition `doneAt` refers to; a changed goal re-arms the target.
    public var goalHash: String?
    /// LLM verdicts by input hash, reused while the input is unchanged.
    public var verdicts: [String: GoalVerdict] = [:]
    public var lastCheckedAt: String?
    public var lastSummary: String?

    public init() {}

    enum CodingKeys: String, CodingKey {
        case sessionId, kicks, lastKickAt, prSignatureAtKick, sessionsCreated, escalation, paused, doneAt, doneBy, goalHash, verdicts, lastCheckedAt, lastSummary
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        kicks = try c.decodeIfPresent(Int.self, forKey: .kicks) ?? 0
        lastKickAt = try c.decodeIfPresent(String.self, forKey: .lastKickAt)
        prSignatureAtKick = try c.decodeIfPresent(String.self, forKey: .prSignatureAtKick)
        sessionsCreated = try c.decodeIfPresent(Int.self, forKey: .sessionsCreated) ?? 0
        escalation = try c.decodeIfPresent(Escalation.self, forKey: .escalation)
        paused = try c.decodeIfPresent(Bool.self, forKey: .paused) ?? false
        doneAt = try c.decodeIfPresent(String.self, forKey: .doneAt)
        doneBy = try c.decodeIfPresent(DoneBy.self, forKey: .doneBy)
        goalHash = try c.decodeIfPresent(String.self, forKey: .goalHash)
        verdicts = try c.decodeIfPresent([String: GoalVerdict].self, forKey: .verdicts) ?? [:]
        lastCheckedAt = try c.decodeIfPresent(String.self, forKey: .lastCheckedAt)
        lastSummary = try c.decodeIfPresent(String.self, forKey: .lastSummary)
    }
}
