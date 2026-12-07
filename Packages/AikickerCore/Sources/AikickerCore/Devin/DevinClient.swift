import Foundation

public struct DevinPullRequest: Codable, Equatable, Sendable, Hashable {
    public var prUrl: String
    public var prState: String?
    public init(prUrl: String, prState: String? = nil) {
        self.prUrl = prUrl
        self.prState = prState
    }
}

public struct DevinSession: Codable, Equatable, Sendable, Identifiable {
    public var id: String { sessionId }
    public var sessionId: String
    public var url: String
    /// `new` | `claimed` | `running` | `exit` | `error` | `suspended` | `resuming`
    public var status: String
    /// running: `working` | `waiting_for_user` | `waiting_for_approval` | `finished`;
    /// suspended: the reason, e.g. `inactivity`, `user_request`, `out_of_credits`.
    public var statusDetail: String?
    public var title: String?
    public var tags: [String]
    /// Unix seconds (milliseconds are tolerated).
    public var createdAt: Double
    public var updatedAt: Double
    public var isArchived: Bool
    public var acusConsumed: Double
    public var pullRequests: [DevinPullRequest]
    public var structuredOutput: JSONValue?

    public init(sessionId: String, url: String = "", status: String = "running", statusDetail: String? = "working",
                title: String? = nil, tags: [String] = [], createdAt: Double = 0, updatedAt: Double = 0,
                isArchived: Bool = false, acusConsumed: Double = 0, pullRequests: [DevinPullRequest] = [],
                structuredOutput: JSONValue? = nil) {
        self.sessionId = sessionId
        self.url = url
        self.status = status
        self.statusDetail = statusDetail
        self.title = title
        self.tags = tags
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isArchived = isArchived
        self.acusConsumed = acusConsumed
        self.pullRequests = pullRequests
        self.structuredOutput = structuredOutput
    }

    enum CodingKeys: String, CodingKey {
        case sessionId, url, status, statusDetail, title, tags, createdAt, updatedAt, isArchived, acusConsumed, pullRequests, structuredOutput
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sessionId = try c.decode(String.self, forKey: .sessionId)
        url = try c.decodeIfPresent(String.self, forKey: .url) ?? "https://app.devin.ai/sessions/\(sessionId)"
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "unknown"
        statusDetail = try c.decodeIfPresent(String.self, forKey: .statusDetail)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        createdAt = try c.decodeIfPresent(Double.self, forKey: .createdAt) ?? 0
        updatedAt = try c.decodeIfPresent(Double.self, forKey: .updatedAt) ?? createdAt
        isArchived = try c.decodeIfPresent(Bool.self, forKey: .isArchived) ?? false
        acusConsumed = try c.decodeIfPresent(Double.self, forKey: .acusConsumed) ?? 0
        pullRequests = try c.decodeIfPresent([DevinPullRequest].self, forKey: .pullRequests) ?? []
        structuredOutput = try c.decodeIfPresent(JSONValue.self, forKey: .structuredOutput)
    }

    public var createdDate: Date { Date(timeIntervalSince1970: toEpochSeconds(createdAt)) }
    public var updatedDate: Date { Date(timeIntervalSince1970: toEpochSeconds(updatedAt)) }
}

public struct DevinMessage: Codable, Equatable, Sendable {
    public var eventId: String
    /// `devin` | `user` | ...
    public var source: String
    public var message: String
    public var createdAt: Double
    public var username: String?

    public init(eventId: String, source: String, message: String, createdAt: Double, username: String? = nil) {
        self.eventId = eventId
        self.source = source
        self.message = message
        self.createdAt = createdAt
        self.username = username
    }

    public var date: Date { Date(timeIntervalSince1970: toEpochSeconds(createdAt)) }
}

public struct CreateSessionInput: Sendable, Equatable {
    public var prompt: String
    public var title: String?
    public var tags: [String]
    public var repos: [String]
    public var playbookId: String?
    public var maxAcuLimit: Int?
}

/// Interface used by the engine; implemented by DevinClient and by test fakes.
public protocol DevinAPI: Sendable {
    func getSession(_ id: String) async throws -> DevinSession?
    /// Newest non-archived session carrying all of `tags`.
    func findLatestSession(tags: [String]) async throws -> DevinSession?
    /// All non-archived sessions of the organization, newest first.
    func listSessions() async throws -> [DevinSession]
    /// All messages of a session, oldest first.
    func listMessages(_ sessionId: String) async throws -> [DevinMessage]
    /// Send a message. The API resumes the session automatically if it is suspended.
    func sendMessage(_ sessionId: String, _ message: String) async throws
    func createSession(_ input: CreateSessionInput) async throws -> DevinSession
}

private struct Paginated<T: Decodable>: Decodable {
    var items: [T]
    var endCursor: String?
    var hasNextPage: Bool?
}

/// Thin client for the Devin v3 Organization API (service user `cog_` key).
public struct DevinClient: DevinAPI {
    let base: String
    let apiKey: String
    let http: HTTPClient

    public init(baseUrl: String, orgId: String, apiKey: String, http: HTTPClient = HTTPClient()) {
        let trimmed = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        let org = orgId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? orgId
        base = "\(trimmed)/v3/organizations/\(org)"
        self.apiKey = apiKey
        self.http = http
    }

    private var headers: [String: String] { ["authorization": "Bearer \(apiKey)"] }
    private func path(_ id: String) -> String { id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id }

    public func getSession(_ id: String) async throws -> DevinSession? {
        try await http.json(DevinSession.self, HTTPRequest(url: "\(base)/sessions/\(path(id))", headers: headers, allow404: true))
    }

    public func findLatestSession(tags: [String]) async throws -> DevinSession? {
        var matches: [DevinSession] = []
        var after: String?
        for _ in 0..<5 {
            var query = tags.map { ("tags", $0) } + [("is_archived", "false"), ("first", "100")]
            if let after { query.append(("after", after)) }
            let page = try await http.json(Paginated<DevinSession>.self, HTTPRequest(url: "\(base)/sessions", headers: headers, query: query))
            // Filter client-side as well, in case the server ignores a filter.
            matches += (page?.items ?? []).filter { s in !s.isArchived && tags.allSatisfy(s.tags.contains) }
            guard matches.isEmpty, page?.hasNextPage == true, let cursor = page?.endCursor else { break }
            after = cursor
        }
        return matches.max { $0.createdAt < $1.createdAt }
    }

    public func listSessions() async throws -> [DevinSession] {
        var all: [DevinSession] = []
        var after: String?
        for _ in 0..<10 {
            var query = [("is_archived", "false"), ("first", "100")]
            if let after { query.append(("after", after)) }
            let page = try await http.json(Paginated<DevinSession>.self, HTTPRequest(url: "\(base)/sessions", headers: headers, query: query))
            all += (page?.items ?? []).filter { !$0.isArchived }
            guard page?.hasNextPage == true, let cursor = page?.endCursor else { break }
            after = cursor
        }
        return all.sorted { $0.createdAt > $1.createdAt }
    }

    public func listMessages(_ sessionId: String) async throws -> [DevinMessage] {
        var all: [DevinMessage] = []
        var after: String?
        for _ in 0..<50 {
            var query = [("first", "200")]
            if let after { query.append(("after", after)) }
            let page = try await http.json(Paginated<DevinMessage>.self,
                                           HTTPRequest(url: "\(base)/sessions/\(path(sessionId))/messages", headers: headers, query: query))
            all += page?.items ?? []
            guard page?.hasNextPage == true, let cursor = page?.endCursor else { break }
            after = cursor
        }
        return all.sorted { $0.createdAt < $1.createdAt }
    }

    public func sendMessage(_ sessionId: String, _ message: String) async throws {
        _ = try await http.data(HTTPRequest(method: "POST", url: "\(base)/sessions/\(path(sessionId))/messages", headers: headers,
                                            body: HTTPClient.body(["message": message])))
    }

    public func createSession(_ input: CreateSessionInput) async throws -> DevinSession {
        let body = try HTTPClient.body([
            "prompt": input.prompt,
            "title": input.title,
            "tags": input.tags,
            "repos": input.repos,
            "playbook_id": input.playbookId,
            "max_acu_limit": input.maxAcuLimit,
        ])
        guard let session = try await http.json(DevinSession.self, HTTPRequest(method: "POST", url: "\(base)/sessions", headers: headers, body: body)) else {
            throw TransportError(message: "Devin returned an empty response when creating a session")
        }
        return session
    }
}

/// Devin timestamps are unix seconds; tolerate milliseconds.
public func toEpochSeconds(_ ts: Double) -> Double { ts > 1e12 ? ts / 1000 : ts }
