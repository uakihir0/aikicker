import Foundation

public struct HTTPError: Error, LocalizedError, Sendable {
    public let method: String
    public let url: String
    public let status: Int
    public let body: String
    public var errorDescription: String? {
        "\(method) \(redact(url)) failed with HTTP \(status): \(String(body.prefix(500)))"
    }
}

public struct TransportError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Sends a request; abstracted so tests can fake the network.
public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionTransport: HTTPTransport {
    let session: URLSession
    public init(session: URLSession = .shared) { self.session = session }
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw TransportError(message: "Non-HTTP response from \(request.url?.absoluteString ?? "?")")
        }
        return (data, http)
    }
}

public struct HTTPRequest: Sendable {
    public var method = "GET"
    public var url: String
    public var headers: [String: String] = [:]
    /// Query parameters, sent in order (repeat a key for arrays).
    public var query: [(String, String)] = []
    public var body: Data?
    public var timeout: TimeInterval = 30
    /// Return nil instead of throwing on 404.
    public var allow404 = false

    public init(method: String = "GET", url: String, headers: [String: String] = [:], query: [(String, String)] = [],
                body: Data? = nil, timeout: TimeInterval = 30, allow404: Bool = false) {
        self.method = method
        self.url = url
        self.headers = headers
        self.query = query
        self.body = body
        self.timeout = timeout
        self.allow404 = allow404
    }
}

/// Small JSON HTTP client with timeouts and retry on 408/429/5xx (honoring Retry-After and Discord's `retry_after`).
public struct HTTPClient: Sendable {
    public let transport: any HTTPTransport
    public init(transport: any HTTPTransport = URLSessionTransport()) { self.transport = transport }

    static let retryable: Set<Int> = [408, 429, 500, 502, 503, 504]
    static let maxAttempts = 3

    /// Raw response body; nil on 204, or on 404 when `allow404`.
    public func data(_ req: HTTPRequest) async throws -> Data? {
        guard var components = URLComponents(string: req.url) else {
            throw TransportError(message: "Invalid URL: \(req.url)")
        }
        if !req.query.isEmpty {
            components.queryItems = (components.queryItems ?? []) + req.query.map { URLQueryItem(name: $0.0, value: $0.1) }
            // `+` is not escaped by URLComponents but means space to most servers.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw TransportError(message: "Invalid URL: \(req.url)") }
        var request = URLRequest(url: url, timeoutInterval: req.timeout)
        request.httpMethod = req.method
        request.setValue("application/json", forHTTPHeaderField: "accept")
        for (k, v) in req.headers { request.setValue(v, forHTTPHeaderField: k) }
        if let body = req.body {
            request.setValue("application/json", forHTTPHeaderField: "content-type")
            request.httpBody = body
        }

        var attempt = 1
        while true {
            let data: Data
            let response: HTTPURLResponse
            do {
                (data, response) = try await transport.send(request)
            } catch {
                if attempt < Self.maxAttempts, !(error is CancellationError) {
                    try await Task.sleep(for: .milliseconds(backoffMs(attempt)))
                    attempt += 1
                    continue
                }
                throw TransportError(message: "\(req.method) \(redact(url.absoluteString)) failed: \(error.localizedDescription)")
            }
            if response.statusCode == 404 && req.allow404 { return nil }
            if response.statusCode == 204 { return nil }
            if (200..<300).contains(response.statusCode) { return data }
            let text = String(decoding: data, as: UTF8.self)
            if Self.retryable.contains(response.statusCode), attempt < Self.maxAttempts {
                try await Task.sleep(for: .milliseconds(retryAfterMs(response, text) ?? backoffMs(attempt)))
                attempt += 1
                continue
            }
            throw HTTPError(method: req.method, url: url.absoluteString, status: response.statusCode, body: text)
        }
    }

    /// Decoded JSON (snake_case keys converted); nil when there is no body.
    public func json<T: Decodable>(_ type: T.Type, _ req: HTTPRequest) async throws -> T? {
        guard let data = try await data(req), !data.isEmpty else { return nil }
        do {
            return try Self.decoder.decode(T.self, from: data)
        } catch {
            throw TransportError(message: "Unexpected response from \(redact(req.url)): \(describe(error))")
        }
    }

    public static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    /// JSON body from a JSON-serializable dictionary (nil values are dropped).
    public static func body(_ object: [String: Any?]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object.compactMapValues { $0 }, options: [.withoutEscapingSlashes])
    }
}

private func backoffMs(_ attempt: Int) -> Int { 500 * (1 << (attempt - 1)) }

private func retryAfterMs(_ res: HTTPURLResponse, _ body: String) -> Int? {
    if let header = res.value(forHTTPHeaderField: "retry-after"), let s = Double(header) {
        return Int(min(s * 1000, 60_000))
    }
    if let data = body.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
       let s = obj["retry_after"] as? Double {
        return Int(min(s * 1000, 60_000))
    }
    return nil
}

func redact(_ url: String) -> String {
    url.replacingOccurrences(of: #"(token|key)=[^&]+"#, with: "$1=***", options: [.regularExpression, .caseInsensitive])
}

/// Readable message for decoding errors.
func describe(_ error: Error) -> String {
    if let e = error as? DecodingError {
        switch e {
        case .keyNotFound(let key, let ctx): return "missing \(path(ctx.codingPath + [key]))"
        case .typeMismatch(_, let ctx), .valueNotFound(_, let ctx), .dataCorrupted(let ctx):
            return "\(ctx.debugDescription) at \(path(ctx.codingPath))"
        @unknown default: return "\(e)"
        }
    }
    return error.localizedDescription
}

private func path(_ keys: [CodingKey]) -> String {
    let p = keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
    return p.isEmpty ? "(root)" : String(p.drop(while: { $0 == "." }))
}
