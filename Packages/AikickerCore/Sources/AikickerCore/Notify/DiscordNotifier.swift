import Foundation

/// Discord notifier backed by a bot token (REST only, no gateway connection).
///
/// - Each escalation is posted to `channelId` and a thread is opened on it.
/// - On later ticks the thread is polled; human replies are forwarded to Devin.
///
/// The bot needs View Channel, Send Messages, Create Public Threads, Send Messages in Threads,
/// Read Message History, and the privileged "Message Content" intent.
public struct DiscordNotifier: Notifier {
    static let api = "https://discord.com/api/v10"
    static let maxContent = 2000

    let token: String
    let channelId: String
    let allowedUserIds: Set<String>
    let mention: String?
    let http: HTTPClient

    public init(token: String, settings: DiscordSettings, http: HTTPClient = HTTPClient()) {
        self.token = token
        channelId = settings.channelId
        allowedUserIds = Set(settings.allowedUserIds)
        mention = settings.mention.nonEmpty
        self.http = http
    }

    public var canReceiveReplies: Bool { true }

    private var headers: [String: String] {
        ["authorization": "Bot \(token)", "user-agent": "DiscordBot (aikicker, 0.1.0)"]
    }

    struct Message: Decodable {
        struct Author: Decodable { var id: String; var username: String; var globalName: String?; var bot: Bool? }
        var id: String
        var content: String
        var author: Author
    }

    public func openEscalation(_ n: EscalationNotice) async throws -> OpenedEscalation {
        let header = "🚨 **aikicker: human input needed** — `\(n.target)` (\(n.repos.joined(separator: ", ")))"
        var lines = [mention.map { "\($0) \(header)" } ?? header]
        if let url = n.sessionUrl { lines.append("Session: <\(url)>") }
        lines += [
            "**Reason:** \(n.reason)",
            "**Question:** \(n.question)",
            "",
            "Reply in this thread to answer Devin (your reply is forwarded as-is).",
            "Commands: `!pause` stop watching · `!resume` start again · `!done` mark goal as achieved",
        ]
        let opener = try await post(channelId, lines.joined(separator: "\n"), allowMentions: mention != nil)
        struct Thread: Decodable { var id: String }
        guard let thread = try await http.json(Thread.self, HTTPRequest(
            method: "POST",
            url: "\(Self.api)/channels/\(channelId)/messages/\(opener.id)/threads",
            headers: headers,
            body: HTTPClient.body(["name": truncate("aikicker: \(n.target)", 100), "auto_archive_duration": 10080])
        )) else { throw TransportError(message: "Discord returned an empty response when creating a thread") }
        return OpenedEscalation(threadId: thread.id)
    }

    public func fetchReplies(threadId: String, afterId: String?) async throws -> [HumanReply] {
        var messages: [Message] = []
        // A thread's first message ID equals the thread ID, so "after thread ID" covers everything.
        var cursor = afterId ?? threadId
        for _ in 0..<10 {
            let batch = try await http.json([Message].self, HTTPRequest(
                url: "\(Self.api)/channels/\(threadId)/messages",
                headers: headers,
                query: [("after", cursor), ("limit", "100")],
                allow404: true
            )) ?? []
            if batch.isEmpty { break }
            messages += batch
            cursor = batch.map(\.id).reduce(cursor) { compareSnowflake($1, $0) > 0 ? $1 : $0 }
            if batch.count < 100 { break }
        }
        return messages
            .sorted { compareSnowflake($0.id, $1.id) < 0 }
            .filter { $0.author.bot != true }
            .filter { allowedUserIds.isEmpty || allowedUserIds.contains($0.author.id) }
            .map { HumanReply(id: $0.id, authorId: $0.author.id, authorName: $0.author.globalName ?? $0.author.username, content: $0.content) }
    }

    public func postToThread(_ threadId: String, _ text: String) async throws {
        _ = try await post(threadId, text, allowMentions: false)
    }

    public func announce(_ text: String) async throws {
        _ = try await post(channelId, text, allowMentions: false)
    }

    @discardableResult
    private func post(_ channel: String, _ content: String, allowMentions: Bool) async throws -> Message {
        // Never let forwarded agent text ping @everyone etc.; only the configured mention.
        let mentions: [String: Any] = ["parse": allowMentions ? ["users", "roles"] : []]
        guard let msg = try await http.json(Message.self, HTTPRequest(
            method: "POST",
            url: "\(Self.api)/channels/\(channel)/messages",
            headers: headers,
            body: HTTPClient.body(["content": truncate(content, Self.maxContent), "allowed_mentions": mentions])
        )) else { throw TransportError(message: "Discord returned an empty response when posting a message") }
        return msg
    }
}

/// Compare Discord snowflake IDs numerically.
public func compareSnowflake(_ a: String, _ b: String) -> Int {
    if a.count != b.count { return a.count < b.count ? -1 : 1 }
    return a == b ? 0 : (a < b ? -1 : 1)
}
