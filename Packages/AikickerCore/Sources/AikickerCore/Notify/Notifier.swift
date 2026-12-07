import Foundation

public struct EscalationNotice: Sendable, Equatable {
    public var target: String
    public var repos: [String]
    public var sessionUrl: String?
    public var reason: String
    /// What the human is asked to decide / answer.
    public var question: String
}

public struct OpenedEscalation: Sendable, Equatable {
    /// Conversation handle (Discord thread ID) used to read human replies later.
    public var threadId: String?
    /// Last message already seen in the thread.
    public var lastSeenId: String?
    public init(threadId: String? = nil, lastSeenId: String? = nil) {
        self.threadId = threadId
        self.lastSeenId = lastSeenId
    }
}

public struct HumanReply: Sendable, Equatable {
    public var id: String
    public var authorId: String
    public var authorName: String
    public var content: String
    public init(id: String, authorId: String, authorName: String, content: String) {
        self.id = id
        self.authorId = authorId
        self.authorName = authorName
        self.content = content
    }
}

/// Channel used to reach humans. Implementations that cannot receive replies return no threadId.
public protocol Notifier: Sendable {
    var canReceiveReplies: Bool { get }
    func openEscalation(_ notice: EscalationNotice) async throws -> OpenedEscalation
    /// Replies posted after `afterId`, oldest first, already filtered to allowed humans.
    func fetchReplies(threadId: String, afterId: String?) async throws -> [HumanReply]
    func postToThread(_ threadId: String, _ text: String) async throws
    /// One-off informational message (e.g. goal achieved).
    func announce(_ text: String) async throws
}

/// Kind of event surfaced to the local user (e.g. as a macOS notification).
public enum LocalEvent: Sendable, Equatable {
    case escalation(EscalationNotice)
    case announcement(String)
}

/// Notifier that only reports locally (log + optional callback, e.g. macOS notifications).
public struct LocalNotifier: Notifier {
    let log: @Sendable (String) -> Void
    let onEvent: @Sendable (LocalEvent) -> Void

    public init(log: @escaping @Sendable (String) -> Void, onEvent: @escaping @Sendable (LocalEvent) -> Void = { _ in }) {
        self.log = log
        self.onEvent = onEvent
    }

    public var canReceiveReplies: Bool { false }

    public func openEscalation(_ n: EscalationNotice) async throws -> OpenedEscalation {
        log("ESCALATION [\(n.target)] \(n.reason)\n  question: \(n.question)\n  session: \(n.sessionUrl ?? "-")")
        onEvent(.escalation(n))
        return OpenedEscalation()
    }
    public func fetchReplies(threadId: String, afterId: String?) async throws -> [HumanReply] { [] }
    public func postToThread(_ threadId: String, _ text: String) async throws { log(text) }
    public func announce(_ text: String) async throws {
        log(text)
        onEvent(.announcement(text))
    }
}

/// Forwards to `primary` and also reports events locally.
public struct TeeNotifier: Notifier {
    let primary: any Notifier
    let onEvent: @Sendable (LocalEvent) -> Void

    public init(primary: any Notifier, onEvent: @escaping @Sendable (LocalEvent) -> Void) {
        self.primary = primary
        self.onEvent = onEvent
    }

    public var canReceiveReplies: Bool { primary.canReceiveReplies }
    public func openEscalation(_ n: EscalationNotice) async throws -> OpenedEscalation {
        let opened = try await primary.openEscalation(n)
        onEvent(.escalation(n))
        return opened
    }
    public func fetchReplies(threadId: String, afterId: String?) async throws -> [HumanReply] {
        try await primary.fetchReplies(threadId: threadId, afterId: afterId)
    }
    public func postToThread(_ threadId: String, _ text: String) async throws { try await primary.postToThread(threadId, text) }
    public func announce(_ text: String) async throws {
        try await primary.announce(text)
        onEvent(.announcement(text))
    }
}
