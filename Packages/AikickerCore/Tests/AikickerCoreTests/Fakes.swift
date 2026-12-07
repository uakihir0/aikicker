import Foundation
@testable import AikickerCore

let NOW = Date(iso: "2026-11-20T12:00:00Z")!
func sec(_ d: Date) -> Double { d.timeIntervalSince1970.rounded(.down) }

func session(_ id: String = "devin-1", status: String = "running", detail: String? = "working", title: String? = nil,
             tags: [String] = ["aikicker:t1"], created: Double? = nil, updated: Double? = nil, prs: [DevinPullRequest] = [],
             archived: Bool = false) -> DevinSession {
    DevinSession(sessionId: id, url: "https://app.devin.ai/sessions/\(id)", status: status, statusDetail: detail, title: title, tags: tags,
                 createdAt: created ?? sec(NOW) - 3600, updatedAt: updated ?? sec(NOW) - 60, isArchived: archived, acusConsumed: 1, pullRequests: prs)
}

func pr(_ repo: String, _ n: Int, _ state: String? = "open") -> DevinPullRequest {
    DevinPullRequest(prUrl: "https://github.com/\(repo)/pull/\(n)", prState: state)
}

final class FakeDevin: DevinAPI, @unchecked Sendable {
    var current: DevinSession?
    var all: [DevinSession] = []
    var messages: [DevinMessage] = []
    var sent: [(id: String, message: String)] = []
    var created: [CreateSessionInput] = []
    var listError: Error?

    init(_ s: DevinSession?) { current = s }

    func getSession(_ id: String) async throws -> DevinSession? {
        if current?.sessionId == id { return current }
        return all.first { $0.sessionId == id }
    }
    func findLatestSession(tags: [String]) async throws -> DevinSession? { current }
    func listSessions() async throws -> [DevinSession] {
        if let listError { throw listError }
        return all
    }
    func listMessages(_ sessionId: String) async throws -> [DevinMessage] { messages }
    func sendMessage(_ sessionId: String, _ message: String) async throws { sent.append((sessionId, message)) }
    func createSession(_ input: CreateSessionInput) async throws -> DevinSession {
        created.append(input)
        current = session("devin-new-\(created.count)", status: "new", detail: nil)
        return current!
    }
}

final class FakeGitHub: GitHubAPI, @unchecked Sendable {
    var pulls: [String: PullRequest] = [:]
    var checks: [String: [CheckRun]] = [:]
    var files: [String: String] = [:]
    func getPull(_ repo: String, _ number: Int) async throws -> PullRequest? { pulls["\(repo)#\(number)"] }
    func listPullFiles(_ repo: String, _ number: Int) async throws -> [PullFile] { [] }
    func listChecks(_ repo: String, _ sha: String) async throws -> [CheckRun] { checks[sha] ?? [] }
    func getFile(_ repo: String, _ path: String, ref: String?) async throws -> String? { files[path] }
}

final class FakeLLM: LLMAPI, @unchecked Sendable {
    var verdict = GoalVerdict(met: true, reason: "looks good")
    var sessionVerdict = GoalVerdict(met: false, reason: "phase 2 still pending")
    var triage = Triage(needsHuman: false, reason: "just asking to proceed", messageToAgent: "Go ahead.")
    var sessionCalls = 0
    var triageCalls = 0
    func judgeGoal(_ input: GoalJudgeInput) async throws -> GoalVerdict { verdict }
    func judgeSession(_ input: SessionJudgeInput) async throws -> GoalVerdict {
        sessionCalls += 1
        return sessionVerdict
    }
    func triageWaiting(_ input: TriageInput) async throws -> Triage {
        triageCalls += 1
        return triage
    }
}

final class FakeNotifier: Notifier, @unchecked Sendable {
    var opened: [EscalationNotice] = []
    var posts: [(thread: String, text: String)] = []
    var announcements: [String] = []
    var replies: [HumanReply] = []
    var canReceiveReplies: Bool { true }
    func openEscalation(_ n: EscalationNotice) async throws -> OpenedEscalation {
        opened.append(n)
        return OpenedEscalation(threadId: "thread-\(opened.count)")
    }
    func fetchReplies(threadId: String, afterId: String?) async throws -> [HumanReply] {
        replies.filter { afterId == nil || compareSnowflake($0.id, afterId!) > 0 }
    }
    func postToThread(_ threadId: String, _ text: String) async throws { posts.append((threadId, text)) }
    func announce(_ text: String) async throws { announcements.append(text) }
}

struct OkRunner: CommandRunner {
    func run(_ command: String, cwd: String?, timeout: TimeInterval) async -> CommandResult { CommandResult(exitCode: 0, output: "") }
}

final class LogSink: @unchecked Sendable {
    var lines: [String] = []
    func log(_ s: String) { lines.append(s) }
}

func deps(_ devin: FakeDevin, github: FakeGitHub = FakeGitHub(), llm: FakeLLM = FakeLLM(), notifier: FakeNotifier = FakeNotifier(),
          sink: LogSink = LogSink(), now: Date = NOW) -> EngineDeps {
    EngineDeps(devin: devin, github: github, llm: llm, notifier: notifier, commands: OkRunner(), log: { sink.log($0) }, now: { now })
}

func config(_ yaml: String, orgId: String? = "org-test") throws -> ResolvedConfig {
    try SettingsIO.decodeConfig(yaml: yaml).resolve(orgIdFallback: orgId)
}
