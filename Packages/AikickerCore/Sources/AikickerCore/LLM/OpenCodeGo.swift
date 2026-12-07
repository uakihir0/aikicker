import Foundation

public struct LLMError: Error, LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// LLM backed by OpenCode Go through its OpenAI-compatible Chat Completions endpoint.
/// OpenCode Go requires a client-specific User-Agent and a stable `x-opencode-session` per conversation.
public struct OpenCodeGoLLM: LLMAPI {
    public static let userAgent = "aikicker/0.1.0"

    let apiKey: String?
    let settings: LLMSettings
    let http: HTTPClient

    public init(apiKey: String?, settings: LLMSettings, http: HTTPClient = HTTPClient()) {
        self.apiKey = apiKey
        self.settings = settings
        self.http = http
    }

    public func judgeGoal(_ input: GoalJudgeInput) async throws -> GoalVerdict {
        try await ask("goal_verdict", Prompts.judgeSystem, Prompts.judge(input), Prompts.verdictSchema, input.conversationId)
    }

    public func judgeSession(_ input: SessionJudgeInput) async throws -> GoalVerdict {
        try await ask("session_verdict", Prompts.sessionSystem, Prompts.session(input), Prompts.verdictSchema, input.conversationId)
    }

    public func triageWaiting(_ input: TriageInput) async throws -> Triage {
        try await ask("triage", Prompts.triageSystem, Prompts.triage(input), Prompts.triageSchema, input.conversationId)
    }

    private func ask<T: Decodable>(_ name: String, _ system: String, _ prompt: String, _ schema: String, _ conversationId: String) async throws -> T {
        guard let apiKey = apiKey.nonEmpty else { throw LLMError(message: "OPENCODE_API_KEY is required for llm checks and triage") }
        var messages: [[String: String]] = [
            ["role": "system", "content": "\(system)\n\nReply with a single JSON object that matches this JSON Schema, and nothing else:\n\(schema)"],
            ["role": "user", "content": prompt],
        ]
        // One retry with feedback when the reply is not valid JSON for the schema.
        var attempt = 1
        while true {
            let content = try await complete(name, messages, schema, conversationId, apiKey)
            switch parseJSONReply(content, as: T.self) {
            case .success(let value):
                return value
            case .failure(let error):
                if attempt >= 2 { throw LLMError(message: "LLM reply did not match the expected schema: \(error.message)") }
                messages.append(["role": "assistant", "content": content])
                messages.append(["role": "user", "content": "That reply was not valid: \(error.message)\nReply again with only the JSON object matching the schema."])
                attempt += 1
            }
        }
    }

    private struct Completion: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { var content: String? }
            var message: Message?
            var finishReason: String?
        }
        var choices: [Choice]?
    }

    private func complete(_ name: String, _ messages: [[String: String]], _ schema: String, _ conversationId: String, _ apiKey: String) async throws -> String {
        let base = settings.baseUrl.hasSuffix("/") ? String(settings.baseUrl.dropLast()) : settings.baseUrl
        var body: [String: Any?] = [
            "model": settings.model,
            "messages": messages,
            "max_tokens": 16000,
            "reasoning_effort": settings.effort.nonEmpty,
        ]
        if settings.jsonSchema {
            let schemaObject = try JSONSerialization.jsonObject(with: Data(schema.utf8))
            body["response_format"] = ["type": "json_schema", "json_schema": ["name": name, "strict": true, "schema": schemaObject]]
        }
        let res = try await http.json(Completion.self, HTTPRequest(
            method: "POST",
            url: "\(base)/chat/completions",
            headers: ["authorization": "Bearer \(apiKey)", "user-agent": Self.userAgent, "x-opencode-session": conversationId],
            body: HTTPClient.body(body),
            timeout: 300
        ))
        let choice = res?.choices?.first
        if choice?.finishReason == "length" { throw LLMError(message: "LLM reply was cut off (max_tokens reached)") }
        guard let content = choice?.message?.content, !content.isEmpty else {
            throw LLMError(message: "LLM returned no content (finish_reason: \(choice?.finishReason ?? "unknown"))")
        }
        return content
    }
}

public struct ReplyParseError: Error, Sendable { public let message: String }

/// Parse a JSON object from a model reply, tolerating code fences or surrounding prose.
public func parseJSONReply<T: Decodable>(_ content: String, as type: T.Type) -> Result<T, ReplyParseError> {
    var candidates = [content.trimmingCharacters(in: .whitespacesAndNewlines)]
    if let fence = content.range(of: #"```(?:json)?\s*([\s\S]*?)```"#, options: .regularExpression) {
        var inner = String(content[fence])
        inner = inner.replacingOccurrences(of: #"^```(?:json)?"#, with: "", options: .regularExpression)
        inner = inner.replacingOccurrences(of: "```", with: "")
        candidates.append(inner.trimmingCharacters(in: .whitespacesAndNewlines))
    }
    if let start = content.firstIndex(of: "{"), let end = content.lastIndex(of: "}"), start < end {
        candidates.append(String(content[start...end]))
    }
    var lastError = "no JSON object found"
    for c in candidates {
        guard let data = c.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil else { continue }
        do {
            return .success(try JSONDecoder().decode(T.self, from: data))
        } catch {
            lastError = describe(error)
        }
    }
    return .failure(ReplyParseError(message: lastError))
}
