import Foundation

public struct PullRequest: Codable, Equatable, Sendable {
    public struct Head: Codable, Equatable, Sendable {
        public var sha: String
        public var ref: String
        public init(sha: String, ref: String) { self.sha = sha; self.ref = ref }
    }
    public struct Base: Codable, Equatable, Sendable {
        public var ref: String
        public init(ref: String) { self.ref = ref }
    }
    public var number: Int
    public var htmlUrl: String
    /// `open` | `closed`
    public var state: String
    public var merged: Bool
    public var title: String
    public var body: String?
    public var head: Head
    public var base: Base

    public init(number: Int, htmlUrl: String = "", state: String = "open", merged: Bool = false, title: String = "PR",
                body: String? = nil, head: Head = Head(sha: "sha", ref: "feature"), base: Base = Base(ref: "main")) {
        self.number = number
        self.htmlUrl = htmlUrl
        self.state = state
        self.merged = merged
        self.title = title
        self.body = body
        self.head = head
        self.base = base
    }

    enum CodingKeys: String, CodingKey { case number, htmlUrl, state, merged, title, body, head, base }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        number = try c.decode(Int.self, forKey: .number)
        htmlUrl = try c.decodeIfPresent(String.self, forKey: .htmlUrl) ?? ""
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? "open"
        merged = try c.decodeIfPresent(Bool.self, forKey: .merged) ?? false
        title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        body = try c.decodeIfPresent(String.self, forKey: .body)
        head = try c.decode(Head.self, forKey: .head)
        base = try c.decode(Base.self, forKey: .base)
    }
}

public struct CheckRun: Codable, Equatable, Sendable {
    public var name: String
    /// `queued` | `in_progress` | `completed`
    public var status: String
    public var conclusion: String?
    public init(name: String, status: String, conclusion: String?) {
        self.name = name
        self.status = status
        self.conclusion = conclusion
    }
}

public struct PullFile: Codable, Equatable, Sendable {
    public var filename: String
    public var status: String
    public var additions: Int
    public var deletions: Int
    public var patch: String?
}

public protocol GitHubAPI: Sendable {
    func getPull(_ repo: String, _ number: Int) async throws -> PullRequest?
    func listPullFiles(_ repo: String, _ number: Int) async throws -> [PullFile]
    /// Check runs plus legacy commit statuses, normalized into CheckRun.
    func listChecks(_ repo: String, _ sha: String) async throws -> [CheckRun]
    /// File content (UTF-8), or nil when the file does not exist.
    func getFile(_ repo: String, _ path: String, ref: String?) async throws -> String?
}

public struct GitHubClient: GitHubAPI {
    let base: String
    let token: String?
    let http: HTTPClient

    public init(token: String?, baseUrl: String = "https://api.github.com", http: HTTPClient = HTTPClient()) {
        base = baseUrl.hasSuffix("/") ? String(baseUrl.dropLast()) : baseUrl
        self.token = token
        self.http = http
    }

    private var headers: [String: String] {
        var h = ["accept": "application/vnd.github+json", "x-github-api-version": "2022-11-28", "user-agent": "aikicker"]
        if let token { h["authorization"] = "Bearer \(token)" }
        return h
    }

    public func getPull(_ repo: String, _ number: Int) async throws -> PullRequest? {
        try await http.json(PullRequest.self, HTTPRequest(url: "\(base)/repos/\(repo)/pulls/\(number)", headers: headers, allow404: true))
    }

    public func listPullFiles(_ repo: String, _ number: Int) async throws -> [PullFile] {
        var files: [PullFile] = []
        for page in 1...10 {
            let batch = try await http.json([PullFile].self, HTTPRequest(url: "\(base)/repos/\(repo)/pulls/\(number)/files", headers: headers,
                                                                        query: [("per_page", "100"), ("page", "\(page)")])) ?? []
            files += batch
            if batch.count < 100 { break }
        }
        return files
    }

    private struct CheckRunsPage: Decodable { var checkRuns: [CheckRun] }
    private struct CombinedStatus: Decodable {
        struct Status: Decodable { var context: String; var state: String }
        var statuses: [Status]
    }

    public func listChecks(_ repo: String, _ sha: String) async throws -> [CheckRun] {
        var runs: [CheckRun] = []
        for page in 1...10 {
            let res = try await http.json(CheckRunsPage.self, HTTPRequest(url: "\(base)/repos/\(repo)/commits/\(sha)/check-runs", headers: headers,
                                                                         query: [("per_page", "100"), ("page", "\(page)"), ("filter", "latest")]))
            let batch = res?.checkRuns ?? []
            runs += batch
            if batch.count < 100 { break }
        }
        let combined = try await http.json(CombinedStatus.self, HTTPRequest(url: "\(base)/repos/\(repo)/commits/\(sha)/status", headers: headers))
        for s in combined?.statuses ?? [] {
            runs.append(CheckRun(
                name: s.context,
                status: s.state == "pending" ? "in_progress" : "completed",
                conclusion: s.state == "pending" ? nil : s.state == "success" ? "success" : "failure"
            ))
        }
        return runs
    }

    private struct Contents: Decodable { var type: String; var content: String?; var encoding: String? }

    public func getFile(_ repo: String, _ path: String, ref: String?) async throws -> String? {
        let encodedPath = path.split(separator: "/", omittingEmptySubsequences: false)
            .map { String($0).addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? String($0) }
            .joined(separator: "/")
        let url = "\(base)/repos/\(repo)/contents/\(encodedPath)"
        let query = ref.map { [("ref", $0)] } ?? []
        guard let res = try await http.json(Contents.self, HTTPRequest(url: url, headers: headers, query: query, allow404: true)) else { return nil }
        if res.type != "file" { throw TransportError(message: "\(repo):\(path) is a \(res.type), not a file") }
        if res.encoding == "base64", let content = res.content,
           let data = Data(base64Encoded: content, options: .ignoreUnknownCharacters) {
            return String(decoding: data, as: UTF8.self)
        }
        // Files over 1 MB come back without inline content; fetch the raw blob instead.
        var raw = headers
        raw["accept"] = "application/vnd.github.raw+json"
        let data = try await http.data(HTTPRequest(url: url, headers: raw, query: query)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Parse GitHub PR URLs (as reported by Devin) into repository + number, de-duplicated.
public func parsePrUrls(_ urls: [String]) -> [(repo: String, number: Int)] {
    let re = try! NSRegularExpression(pattern: #"github\.com/([^/]+/[^/]+)/pull/(\d+)"#)
    var seen = Set<String>()
    var out: [(repo: String, number: Int)] = []
    for url in urls {
        guard let m = re.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)),
              let r = Range(m.range(at: 1), in: url), let n = Range(m.range(at: 2), in: url),
              let number = Int(url[n]) else { continue }
        let repo = String(url[r])
        if seen.insert("\(repo.lowercased())#\(number)").inserted { out.append((repo, number)) }
    }
    return out
}
